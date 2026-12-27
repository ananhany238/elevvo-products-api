<#
Creates a custom-format backup (pg_dump -Fc) of the database named in PGDATABASE, checks it,
records a manifest of the data, and applies the retention policy.

    . .\scripts\backup\env.example.ps1
    .\scripts\backup\Backup-Database.ps1 -Keep 5

Exit code 0 = backup created and verified, 1 = failure (see backups\backup.log).
#>
param(
    [int]$Keep = 5,
    [string]$Service = 'postgres'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'BackupCommon.ps1')
Set-Location (Get-RepoRoot)

$backupDir = 'backups'
Initialize-Log -Path (Join-Path $backupDir 'backup.log')

try {
    $settings = Get-DbSettings
    $context = New-ComposeContext -Service $Service

    $backup = New-DatabaseBackup -Context $context -User $settings.User -Database $settings.Database `
        -BackupDir $backupDir -Keep $Keep

    Write-Log ("RESULT: SUCCESS  file={0}  size={1} bytes  duration={2:N1}s" -f `
        $backup.FileName, $backup.SizeBytes, $backup.DurationSeconds) 'OK'
    exit 0
}
catch {
    Write-Log ("RESULT: FAILURE  {0}" -f $_.Exception.Message) 'ERROR'
    exit 1
}
