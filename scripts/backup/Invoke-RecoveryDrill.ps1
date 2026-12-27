<#
A complete recovery drill, run ONLY on disposable sample data:

  1. create a disposable database (<PGDATABASE>_drill) and fill it with sample data
  2. back it up (pg_dump -Fc) and record a manifest
  3. write a few more rows AFTER the backup (they will be lost: this is the RPO)
  4. simulate a data-loss event (drop the tables)
  5. restore the backup into a separate database (<PGDATABASE>_drill_restore_test), measuring the RTO
  6. validate: row counts, content checksums, representative records, smoke queries
  7. negative control: prove the validation FAILS when the data is wrong
  8. (-AlsoInContainer) repeat the restore in a brand-new disposable container

    . .\scripts\backup\env.example.ps1
    .\scripts\backup\Invoke-RecoveryDrill.ps1 -AlsoInContainer

Exit code 0 = drill passed, 1 = failed. A Markdown report is written to docs\drill-output\.
#>
param(
    [int]$Keep = 5,
    [string]$Service = 'postgres',
    [string]$ReportDir = 'docs\drill-output',
    [switch]$AlsoInContainer,
    [switch]$Cleanup
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'BackupCommon.ps1')
Set-Location (Get-RepoRoot)

$backupDir = 'backups'
Initialize-Log -Path (Join-Path $backupDir 'recovery-drill.log')
New-Item -ItemType Directory -Force -Path $backupDir, $ReportDir | Out-Null

$drillStartedUtc = [DateTime]::UtcNow
$steps = New-Object System.Collections.Generic.List[object]
$failed = $false
$rtoSeconds = $null
$rpoSeconds = $null
$lostRows = 0
$validation = $null
$negativeControl = 'not run'
$containerResult = 'not requested'

function Add-Step {
    param([string]$Name, [string]$Result, [string]$Detail = '')
    $steps.Add([pscustomobject]@{ Step = $Name; Result = $Result; Detail = $Detail }) | Out-Null
    Write-Log ("{0}: {1}  {2}" -f $Name, $Result, $Detail)
}

try {
    $settings = Get-DbSettings
    $user = $settings.User
    $context = New-ComposeContext -Service $Service
    $sourceDb = '{0}_drill' -f $settings.Database
    $restoreDb = '{0}_drill_restore_test' -f $settings.Database
    Assert-DisposableName -Name $sourceDb
    Assert-DisposableName -Name $restoreDb

    Write-Log ("Recovery drill started. Disposable databases: '{0}' (source) and '{1}' (restore target)" -f $sourceDb, $restoreDb)

    # 0. Is the database server reachable?
    try {
        Invoke-Psql -Context $context -User $user -Database 'postgres' -Sql 'SELECT 1;' | Out-Null
    }
    catch {
        throw "Cannot reach PostgreSQL through docker compose. Is Docker Desktop running, and the service started (docker compose up -d postgres)? $($_.Exception.Message)"
    }

    # 1. Disposable source database with sample data
    Invoke-Psql -Context $context -User $user -Database 'postgres' `
        -Sql ('DROP DATABASE IF EXISTS "{0}" WITH (FORCE);' -f $sourceDb) | Out-Null
    Invoke-Psql -Context $context -User $user -Database 'postgres' `
        -Sql ('CREATE DATABASE "{0}";' -f $sourceDb) | Out-Null
    $sampleSql = Get-Content -Raw -Path (Join-Path $PSScriptRoot 'sample-data.sql')
    Invoke-Psql -Context $context -User $user -Database $sourceDb -Sql $sampleSql | Out-Null
    $productsBefore = [long](Invoke-Psql -Context $context -User $user -Database $sourceDb -Sql 'SELECT count(*) FROM "Products";')
    Add-Step '1. Sample data loaded' 'OK' ("{0} products in '{1}'" -f $productsBefore, $sourceDb)

    # 2. Backup
    $backup = New-DatabaseBackup -Context $context -User $user -Database $sourceDb -BackupDir $backupDir -Keep $Keep
    $manifest = Read-Manifest -BackupFilePath $backup.FilePath
    Add-Step '2. Backup created' 'OK' ("{0} ({1} bytes, {2:N1}s)" -f $backup.FileName, $backup.SizeBytes, $backup.DurationSeconds)

    # 3. Writes after the backup: these are the data a restore cannot bring back
    Start-Sleep -Seconds 2
    Invoke-Psql -Context $context -User $user -Database $sourceDb -Sql @'
INSERT INTO "Products" ("Name", "Description", "Price", "Stock", "CreatedAt", "UpdatedAt")
SELECT 'Written after the backup ' || g, 'Will be lost', 1.00, 1, now(), now() FROM generate_series(1, 5) AS g;
'@ | Out-Null
    $productsAtFailure = [long](Invoke-Psql -Context $context -User $user -Database $sourceDb -Sql 'SELECT count(*) FROM "Products";')
    $lostRows = $productsAtFailure - $productsBefore
    Add-Step '3. Writes after the backup' 'OK' ("{0} new rows exist only in the live database" -f $lostRows)

    # 4. Simulated data-loss event
    $failureUtc = [DateTime]::UtcNow
    Invoke-Psql -Context $context -User $user -Database $sourceDb -Sql @'
DROP TABLE "OutboxMessages";
DROP TABLE "WebhookEvents";
DROP TABLE "Products";
'@ | Out-Null
    $stillThere = Invoke-Psql -Context $context -User $user -Database $sourceDb -Sql `
        "SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public';"
    if ([long]$stillThere -ne 0) {
        throw "The simulated failure did not remove the tables ($stillThere left)"
    }
    Add-Step '4. Data-loss event simulated' 'OK' 'all tables dropped from the source database'

    # 5. Restore into a separate database, timing it
    $restoreSeconds = Restore-DatabaseBackup -Context $context -User $user -TargetDatabase $restoreDb `
        -DumpPathInServer ("/backups/{0}" -f $backup.FileName)
    $rtoSeconds = $restoreSeconds
    $rpoSeconds = ($failureUtc - $backup.StartedUtc).TotalSeconds
    Add-Step '5. Restore completed' 'OK' ("{0:N1}s into '{1}'" -f $restoreSeconds, $restoreDb)

    # 6. Validate against the manifest
    $validation = Test-RestoredDatabase -Context $context -User $user -Database $restoreDb -Manifest $manifest
    if ($validation.Passed) {
        Add-Step '6. Validation' 'PASS' ("{0} tables: counts, checksums and sample records match" -f @($manifest.tables).Count)
    }
    else {
        foreach ($failure in $validation.Failures) { Write-Log ("VALIDATION FAILED: {0}" -f $failure) 'ERROR' }
        Add-Step '6. Validation' 'FAIL' ($validation.Failures -join '; ')
        $failed = $true
    }
    foreach ($line in $validation.SmokeResults) { Write-Log ("Smoke: {0}" -f $line) }

    # The restored database must NOT contain the rows written after the backup
    $restoredProducts = [long](Invoke-Psql -Context $context -User $user -Database $restoreDb -Sql 'SELECT count(*) FROM "Products";')
    if ($restoredProducts -ne $productsBefore) {
        Add-Step '6b. Restored data is the backup-time state' 'FAIL' ("expected {0} products, found {1}" -f $productsBefore, $restoredProducts)
        $failed = $true
    }
    else {
        Add-Step '6b. Restored data is the backup-time state' 'OK' ("{0} products (the {1} later rows are lost, as expected)" -f $restoredProducts, $lostRows)
    }

    # 7. Negative control: validation must FAIL on wrong data, or it proves nothing
    $tampered = $manifest | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $tampered.tables[0].rows = [long]$tampered.tables[0].rows + 1
    $tampered.tables[0].checksum = 'tampered'
    $control = Test-RestoredDatabase -Context $context -User $user -Database $restoreDb -Manifest $tampered
    if ($control.Passed) {
        $negativeControl = 'FAILED: validation accepted tampered expectations'
        Add-Step '7. Negative control' 'FAIL' 'validation did not notice wrong data'
        $failed = $true
    }
    else {
        $negativeControl = 'OK: validation rejected tampered expectations'
        Add-Step '7. Negative control' 'OK' 'validation correctly rejects wrong data'
    }

    # 8. Optional: restore into a brand-new disposable container
    if ($AlsoInContainer) {
        & (Join-Path $PSScriptRoot 'Test-RestoreInContainer.ps1') -BackupFile $backup.FilePath
        if ($LASTEXITCODE -eq 0) {
            $containerResult = 'PASS'
            Add-Step '8. Restore in a disposable container' 'PASS' 'fresh server, validated against the manifest'
        }
        else {
            $containerResult = 'FAIL'
            Add-Step '8. Restore in a disposable container' 'FAIL' 'see backups\restore.log'
            $failed = $true
        }
    }
}
catch {
    Write-Log ("Drill aborted: {0}" -f $_.Exception.Message) 'ERROR'
    Add-Step 'Drill aborted' 'FAIL' $_.Exception.Message
    $failed = $true
}
finally {
    if ($Cleanup -and $settings) {
        try {
            foreach ($db in @($sourceDb, $restoreDb)) {
                Assert-DisposableName -Name $db
                Invoke-Psql -Context $context -User $user -Database 'postgres' `
                    -Sql ('DROP DATABASE IF EXISTS "{0}" WITH (FORCE);' -f $db) | Out-Null
            }
            Write-Log 'Cleanup: dropped the disposable drill databases'
        }
        catch {
            Write-Log ("Cleanup failed: {0}" -f $_.Exception.Message) 'WARN'
        }
    }
}

# ---------------------------------------------------------------- report
$finishedUtc = [DateTime]::UtcNow
$verdict = 'PASS'
if ($failed) { $verdict = 'FAIL' }

$report = New-Object System.Collections.Generic.List[string]
$report.Add('# Recovery drill report')
$report.Add('')
$report.Add(('- **Result:** {0}' -f $verdict))
$report.Add(('- **Started (UTC):** {0}' -f $drillStartedUtc.ToString('yyyy-MM-dd HH:mm:ss')))
$report.Add(('- **Finished (UTC):** {0}' -f $finishedUtc.ToString('yyyy-MM-dd HH:mm:ss')))
$report.Add('- **Data:** disposable sample data only (databases named *_drill and *_drill_restore_test)')
$report.Add('')
$report.Add('## Measurements')
$report.Add('')
$report.Add('| Metric | Value | How it is measured |')
$report.Add('|---|---|---|')
if ($null -ne $rtoSeconds) {
    $report.Add(('| RTO (restore step) | {0:N1} s | Stopwatch around create database + pg_restore |' -f $rtoSeconds))
    $report.Add(('| RPO (estimate) | {0:N1} s | Failure time minus the time the backup snapshot started |' -f $rpoSeconds))
    $report.Add(('| Rows lost to the RPO | {0} | Rows written after the backup and before the failure |' -f $lostRows))
}
$report.Add(('| Disposable-container restore | {0} | Test-RestoreInContainer.ps1 |' -f $containerResult))
$report.Add(('| Negative control | {0} | Validation must reject tampered expectations |' -f $negativeControl))
$report.Add('')
$report.Add('## Steps')
$report.Add('')
$report.Add('| Step | Result | Detail |')
$report.Add('|---|---|---|')
foreach ($s in $steps) {
    $report.Add(('| {0} | {1} | {2} |' -f $s.Step, $s.Result, ($s.Detail -replace '\|', '/')))
}
if ($null -ne $validation) {
    $report.Add('')
    $report.Add('## Validation of the restored database')
    $report.Add('')
    $report.Add('| Table | Rows expected | Rows restored | Content checksum | Sample record |')
    $report.Add('|---|---|---|---|---|')
    foreach ($expected in @($manifest.tables)) {
        $found = @($validation.Actual.tables | Where-Object { $_.name -eq $expected.name }) | Select-Object -First 1
        if ($null -eq $found) {
            $report.Add(('| {0} | {1} | missing | n/a | n/a |' -f $expected.name, $expected.rows))
        }
        else {
            $checksumOk = 'differs'
            if ($found.checksum -eq $expected.checksum) { $checksumOk = 'match' }
            $sampleOk = 'differs'
            if ($found.sample -eq $expected.sample) { $sampleOk = 'match' }
            $report.Add(('| {0} | {1} | {2} | {3} | {4} |' -f $expected.name, $expected.rows, $found.rows, $checksumOk, $sampleOk))
        }
    }
    $report.Add('')
    $report.Add('## Smoke queries on the restored database')
    $report.Add('')
    foreach ($line in $validation.SmokeResults) { $report.Add(('- {0}' -f $line)) }
}

$reportPath = Join-Path $ReportDir ('drill-{0}.md' -f $drillStartedUtc.ToString('yyyyMMdd-HHmmss'))
$report | Set-Content -Path $reportPath -Encoding UTF8

Write-Host ''
Write-Host ('Drill {0}.  Report: {1}' -f $verdict, $reportPath)
if ($null -ne $rtoSeconds) {
    Write-Host ('RTO (restore step): {0:N1}s    RPO estimate: {1:N1}s    Rows lost after the last backup: {2}' -f $rtoSeconds, $rpoSeconds, $lostRows)
}

if ($failed) { exit 1 }
exit 0
