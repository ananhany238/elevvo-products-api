# Shared helpers for the backup, restore and recovery-drill scripts.
# Written for Windows PowerShell 5.1. Dot-source it:  . (Join-Path $PSScriptRoot 'BackupCommon.ps1')

$ErrorActionPreference = 'Stop'
$script:LogFile = $null

function Get-RepoRoot {
    return (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
}

# ---------------------------------------------------------------- logging

function Initialize-Log {
    param([string]$Path)

    $directory = Split-Path -Parent $Path
    if ($directory -and -not (Test-Path $directory)) {
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
    }
    $script:LogFile = $Path
}

# Every line has a UTC timestamp and a level, and goes to the console and to the log file
function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')

    $line = '{0} [{1}] {2}' -f [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ss.fffZ'), $Level, $Message

    $color = 'Gray'
    if ($Level -eq 'ERROR') { $color = 'Red' }
    elseif ($Level -eq 'WARN') { $color = 'Yellow' }
    elseif ($Level -eq 'OK') { $color = 'Green' }

    Write-Host $line -ForegroundColor $color
    if ($script:LogFile) {
        Add-Content -Path $script:LogFile -Value $line
    }
}

# ---------------------------------------------------------------- settings (environment variables only)

function Get-DbSettings {
    $missing = @()
    foreach ($name in @('PGUSER', 'PGPASSWORD', 'PGDATABASE')) {
        if (-not [Environment]::GetEnvironmentVariable($name)) {
            $missing += $name
        }
    }

    if ($missing.Count -gt 0) {
        $message = 'Missing environment variables: {0}. Set them in your session (see scripts\backup\env.example.ps1). ' +
                   'Never put real credentials in a file that is committed.'
        throw ($message -f ($missing -join ', '))
    }

    return [pscustomobject]@{ User = $env:PGUSER; Database = $env:PGDATABASE }
}

# Only databases whose name ends in _restore_test or _drill can be dropped or overwritten by these scripts
function Assert-DisposableName {
    param([string]$Name)

    if ($Name -notmatch '^[A-Za-z0-9_]+_(restore_test|drill)$') {
        throw "Refusing to touch database '$Name': scripts only drop or overwrite databases named *_restore_test or *_drill."
    }
}

# ---------------------------------------------------------------- running commands in the database server

function Invoke-Native {
    param(
        [string]$Exe,
        [string[]]$Arguments,
        [string]$InputText = $null,
        [switch]$AllowFailure
    )

    if ($null -ne $InputText) {
        $output = $InputText | & $Exe @Arguments
    }
    else {
        $output = & $Exe @Arguments
    }
    $code = $LASTEXITCODE

    if ($code -ne 0 -and -not $AllowFailure) {
        throw ("'{0} {1}' failed with exit code {2}" -f $Exe, ($Arguments -join ' '), $code)
    }

    $lines = @()
    if ($null -ne $output) {
        $lines = @($output)
    }

    return [pscustomobject]@{ ExitCode = $code; Output = $lines }
}

# A "context" says WHERE the PostgreSQL tools run: the compose service, or a disposable container
function New-ComposeContext {
    param([string]$Service = 'postgres')
    return [pscustomobject]@{ Kind = 'compose'; Service = $Service; Name = $null }
}

function New-ContainerContext {
    param([string]$Name)
    return [pscustomobject]@{ Kind = 'container'; Service = $null; Name = $Name }
}

function Get-ExecPrefix {
    param($Context)

    if ($Context.Kind -eq 'compose') {
        # "-e PGPASSWORD" without a value forwards the variable from this session: no password on the command line
        return @('compose', 'exec', '-T', '-e', 'PGPASSWORD', $Context.Service)
    }

    return @('exec', '-i', $Context.Name)
}

function Invoke-InDatabaseServer {
    param($Context, [string[]]$Command, [string]$InputText = $null, [switch]$AllowFailure)

    $dockerArgs = @(Get-ExecPrefix -Context $Context) + $Command
    return Invoke-Native -Exe 'docker' -Arguments $dockerArgs -InputText $InputText -AllowFailure:$AllowFailure
}

# The SQL goes in through standard input, which avoids every quoting problem of Windows PowerShell 5.1
function Invoke-Psql {
    param($Context, [string]$User, [string]$Database, [string]$Sql)

    $command = @('psql', '-U', $User, '-d', $Database, '-X', '-q', '-A', '-t', '-v', 'ON_ERROR_STOP=1', '-f', '-')
    $result = Invoke-InDatabaseServer -Context $Context -Command $command -InputText $Sql
    return (($result.Output -join "`n").Trim())
}

function ConvertTo-QuotedIdentifier {
    param([string]$Name)
    return '"' + $Name.Replace('"', '""') + '"'
}

# ---------------------------------------------------------------- manifest: what the data looked like

# For every table: row count, a checksum of ALL its content, and one representative record
function Get-DatabaseManifest {
    param($Context, [string]$User, [string]$Database)

    $tableList = Invoke-Psql -Context $Context -User $User -Database $Database -Sql @"
SELECT table_name FROM information_schema.tables
WHERE table_schema = 'public' AND table_type = 'BASE TABLE' ORDER BY table_name;
"@

    $tables = @()
    foreach ($name in ($tableList -split "`n" | Where-Object { $_ })) {
        $quoted = ConvertTo-QuotedIdentifier -Name $name

        $rows = Invoke-Psql -Context $Context -User $User -Database $Database -Sql "SELECT count(*) FROM $quoted;"
        $checksum = Invoke-Psql -Context $Context -User $User -Database $Database -Sql @"
SELECT md5(COALESCE(string_agg(t::text, E'\n' ORDER BY t::text), '')) FROM $quoted AS t;
"@
        $sample = Invoke-Psql -Context $Context -User $User -Database $Database -Sql @"
SELECT COALESCE((SELECT row_to_json(t)::text FROM $quoted AS t ORDER BY t::text LIMIT 1), '');
"@

        $tables += [pscustomobject]@{
            name     = $name
            rows     = [long]$rows
            checksum = $checksum
            sample   = $sample
        }
    }

    return [pscustomobject]@{
        database   = $Database
        capturedAt = [DateTime]::UtcNow.ToString('o')
        tables     = $tables
    }
}

# ---------------------------------------------------------------- backup

function New-DatabaseBackup {
    param($Context, [string]$User, [string]$Database, [string]$BackupDir, [int]$Keep)

    New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null

    $startedUtc = [DateTime]::UtcNow
    $stamp = $startedUtc.ToString('yyyyMMdd-HHmmss') + 'Z'
    $fileName = '{0}-{1}.dump' -f $Database, $stamp
    $hostPath = Join-Path $BackupDir $fileName
    $manifestPath = $hostPath + '.manifest.json'

    Write-Log ("Backup of '{0}' started -> {1}" -f $Database, $fileName)
    $stopwatch = [Diagnostics.Stopwatch]::StartNew()

    # 1. Record what the data looks like right now, so a restore can be checked against it
    $manifest = Get-DatabaseManifest -Context $Context -User $User -Database $Database

    # 2. Custom-format dump, written into the folder that is mounted at /backups in the container
    Invoke-InDatabaseServer -Context $Context -Command @(
        'pg_dump', '-Fc', '-U', $User, '-d', $Database, '-f', "/backups/$fileName") | Out-Null

    # 3. The file must exist and must not be empty
    if (-not (Test-Path $hostPath)) {
        throw "pg_dump reported success but '$hostPath' does not exist"
    }
    $size = (Get-Item $hostPath).Length
    if ($size -le 0) {
        throw "Backup file '$fileName' is empty"
    }

    # 4. Integrity check: pg_restore must be able to read the archive's table of contents
    Invoke-InDatabaseServer -Context $Context -Command @('pg_restore', '--list', "/backups/$fileName") | Out-Null

    $stopwatch.Stop()
    $completedUtc = [DateTime]::UtcNow

    $manifest | Add-Member -NotePropertyName backupFile -NotePropertyValue $fileName
    $manifest | Add-Member -NotePropertyName snapshotStartedUtc -NotePropertyValue $startedUtc.ToString('o')
    $manifest | Add-Member -NotePropertyName completedUtc -NotePropertyValue $completedUtc.ToString('o')
    $manifest | ConvertTo-Json -Depth 6 | Set-Content -Path $manifestPath -Encoding UTF8

    Write-Log ("Backup finished: {0} bytes in {1:N1}s, {2} tables recorded in the manifest" -f `
        $size, $stopwatch.Elapsed.TotalSeconds, @($manifest.tables).Count) 'OK'

    $removed = Remove-OldBackups -BackupDir $BackupDir -Database $Database -Keep $Keep

    return [pscustomobject]@{
        FilePath        = (Resolve-Path $hostPath).Path
        FileName        = $fileName
        ManifestPath    = $manifestPath
        SizeBytes       = $size
        StartedUtc      = $startedUtc
        CompletedUtc    = $completedUtc
        DurationSeconds = $stopwatch.Elapsed.TotalSeconds
        RemovedOld      = $removed
    }
}

# Retention policy: keep the newest $Keep backups of this database, delete the rest
function Remove-OldBackups {
    param([string]$BackupDir, [string]$Database, [int]$Keep)

    $files = @(Get-ChildItem -Path $BackupDir -Filter ('{0}-*.dump' -f $Database) -File |
        Sort-Object LastWriteTimeUtc -Descending)

    $removed = @()
    if ($files.Count -gt $Keep) {
        foreach ($old in ($files | Select-Object -Skip $Keep)) {
            Remove-Item -Path $old.FullName -Force
            $manifest = $old.FullName + '.manifest.json'
            if (Test-Path $manifest) {
                Remove-Item -Path $manifest -Force
            }
            $removed += $old.Name
            Write-Log ("Retention (keep {0}): deleted old backup {1}" -f $Keep, $old.Name)
        }
    }

    return $removed
}

function Get-LatestBackup {
    param([string]$BackupDir, [string]$Database)

    if (-not (Test-Path $BackupDir)) {
        return $null
    }

    return Get-ChildItem -Path $BackupDir -Filter ('{0}-*.dump' -f $Database) -File |
        Sort-Object LastWriteTimeUtc -Descending |
        Select-Object -First 1
}

# ---------------------------------------------------------------- restore and validation

function Restore-DatabaseBackup {
    param($Context, [string]$User, [string]$TargetDatabase, [string]$DumpPathInServer)

    Assert-DisposableName -Name $TargetDatabase

    $stopwatch = [Diagnostics.Stopwatch]::StartNew()

    Invoke-Psql -Context $Context -User $User -Database 'postgres' `
        -Sql ('DROP DATABASE IF EXISTS "{0}" WITH (FORCE);' -f $TargetDatabase) | Out-Null
    Invoke-Psql -Context $Context -User $User -Database 'postgres' `
        -Sql ('CREATE DATABASE "{0}";' -f $TargetDatabase) | Out-Null

    Invoke-InDatabaseServer -Context $Context -Command @(
        'pg_restore', '-U', $User, '-d', $TargetDatabase, '--no-owner', '--exit-on-error', $DumpPathInServer) | Out-Null

    $stopwatch.Stop()
    return $stopwatch.Elapsed.TotalSeconds
}

# Compares the restored database with the manifest taken at backup time, then runs smoke queries
function Test-RestoredDatabase {
    param($Context, [string]$User, [string]$Database, $Manifest)

    $failures = New-Object System.Collections.Generic.List[string]
    $smoke = New-Object System.Collections.Generic.List[string]

    $actual = Get-DatabaseManifest -Context $Context -User $User -Database $Database

    foreach ($expected in @($Manifest.tables)) {
        $found = @($actual.tables | Where-Object { $_.name -eq $expected.name }) | Select-Object -First 1

        if ($null -eq $found) {
            $failures.Add(("table '{0}' is missing after the restore" -f $expected.name))
            continue
        }

        if ([long]$found.rows -ne [long]$expected.rows) {
            $failures.Add(("table '{0}': expected {1} rows, restored {2}" -f $expected.name, $expected.rows, $found.rows))
        }
        if ($found.checksum -ne $expected.checksum) {
            $failures.Add(("table '{0}': content checksum differs" -f $expected.name))
        }
        if ($found.sample -ne $expected.sample) {
            $failures.Add(("table '{0}': representative record differs" -f $expected.name))
        }
    }

    # Smoke queries: the restored database must answer real questions, not just have the right counts
    $names = @($actual.tables | ForEach-Object { $_.name })
    try {
        if ($names -contains 'Products') {
            $inStock = Invoke-Psql -Context $Context -User $User -Database $Database `
                -Sql 'SELECT count(*) FROM "Products" WHERE "Stock" > 0;'
            $smoke.Add(('Products with stock > 0: {0}' -f $inStock))
        }
        if (($names -contains 'WebhookEvents') -and ($names -contains 'OutboxMessages')) {
            $joined = Invoke-Psql -Context $Context -User $User -Database $Database -Sql @'
SELECT count(*) FROM "WebhookEvents" e JOIN "OutboxMessages" o ON o."EventId" = e."EventId";
'@
            $smoke.Add(('Events joined with their outbox messages: {0}' -f $joined))
        }
        if ($smoke.Count -eq 0) {
            $smoke.Add(('SELECT 1 -> {0}' -f (Invoke-Psql -Context $Context -User $User -Database $Database -Sql 'SELECT 1;')))
        }
    }
    catch {
        $failures.Add(("smoke query failed: {0}" -f $_.Exception.Message))
    }

    return [pscustomobject]@{
        Passed       = ($failures.Count -eq 0)
        Failures     = $failures.ToArray()
        SmokeResults = $smoke.ToArray()
        Actual       = $actual
    }
}

function Read-Manifest {
    param([string]$BackupFilePath)

    $path = $BackupFilePath + '.manifest.json'
    if (-not (Test-Path $path)) {
        throw "No manifest next to the backup ('$path'). Without it the restore cannot be validated."
    }

    return (Get-Content -Raw -Path $path | ConvertFrom-Json)
}
