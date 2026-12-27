<#
BONUS: restores a backup into a DISPOSABLE PostgreSQL container (a fresh server that has never
seen the original database), validates the data against the manifest, and removes the container.
The script FAILS (exit code 1) if the restored database does not pass validation.

    .\scripts\backup\Test-RestoreInContainer.ps1                   # latest backup of $env:PGDATABASE
    .\scripts\backup\Test-RestoreInContainer.ps1 -BackupFile backups\productsdb_drill-20261126-120000Z.dump
#>
param(
    [string]$BackupFile,
    [string]$Image = 'postgres:16-alpine'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'BackupCommon.ps1')
Set-Location (Get-RepoRoot)

$backupDir = 'backups'
Initialize-Log -Path (Join-Path $backupDir 'restore.log')

$containerName = 'pg-restore-test-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
$containerPassword = [Guid]::NewGuid().ToString('N')   # random, used once, never stored
$exitCode = 1
$containerStarted = $false

try {
    $settings = Get-DbSettings

    if (-not $BackupFile) {
        $latest = Get-LatestBackup -BackupDir $backupDir -Database $settings.Database
        if ($null -eq $latest) {
            throw "No backup of '$($settings.Database)' found in .\backups."
        }
        $BackupFile = $latest.FullName
    }
    $BackupFile = (Resolve-Path $BackupFile).Path
    $manifest = Read-Manifest -BackupFilePath $BackupFile

    Write-Log ("Starting disposable container {0} ({1})" -f $containerName, $Image)
    Invoke-Native -Exe 'docker' -Arguments @(
        'run', '-d', '--name', $containerName, '-e', "POSTGRES_PASSWORD=$containerPassword", $Image) | Out-Null
    $containerStarted = $true

    # The official image starts a temporary server to initialise itself, then restarts.
    # Wait for the SECOND "ready to accept connections" before using it.
    $ready = $false
    for ($i = 0; $i -lt 90; $i++) {
        $logs = cmd /c "docker logs $containerName 2>&1"
        $readyCount = @($logs | Where-Object { $_ -match 'ready to accept connections' }).Count
        if ($readyCount -ge 2) {
            $probe = Invoke-Native -Exe 'docker' -Arguments @('exec', $containerName, 'pg_isready', '-U', 'postgres') -AllowFailure
            if ($probe.ExitCode -eq 0) {
                $ready = $true
                break
            }
        }
        Start-Sleep -Seconds 1
    }
    if (-not $ready) {
        throw 'The disposable container did not become ready within 90 seconds'
    }
    Write-Log 'Container is ready'

    Invoke-Native -Exe 'docker' -Arguments @('cp', $BackupFile, ($containerName + ':/tmp/restore.dump')) | Out-Null

    $context = New-ContainerContext -Name $containerName
    $targetDatabase = '{0}_restore_test' -f $settings.Database

    $restoreSeconds = Restore-DatabaseBackup -Context $context -User 'postgres' `
        -TargetDatabase $targetDatabase -DumpPathInServer '/tmp/restore.dump'
    Write-Log ("Restore into the fresh container finished in {0:N1}s" -f $restoreSeconds) 'OK'

    $validation = Test-RestoredDatabase -Context $context -User 'postgres' -Database $targetDatabase -Manifest $manifest
    foreach ($line in $validation.SmokeResults) { Write-Log ("Smoke: {0}" -f $line) }

    if ($validation.Passed) {
        Write-Log ("RESULT: SUCCESS  restored in a disposable container, {0} tables validated" -f @($manifest.tables).Count) 'OK'
        $exitCode = 0
    }
    else {
        foreach ($failure in $validation.Failures) { Write-Log ("VALIDATION FAILED: {0}" -f $failure) 'ERROR' }
        Write-Log 'RESULT: FAILURE (restored data does not match the backup manifest)' 'ERROR'
        $exitCode = 1
    }
}
catch {
    Write-Log ("RESULT: FAILURE  {0}" -f $_.Exception.Message) 'ERROR'
    $exitCode = 1
}
finally {
    if ($containerStarted) {
        Write-Log ("Removing disposable container {0}" -f $containerName)
        Invoke-Native -Exe 'docker' -Arguments @('rm', '-f', $containerName) -AllowFailure | Out-Null
    }
}

exit $exitCode
