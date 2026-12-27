<#
Restores a backup into a SEPARATE test database (<PGDATABASE>_restore_test), then validates it
against the manifest and runs smoke queries. It never overwrites the real database.

    .\scripts\backup\Restore-Database.ps1                  # latest backup of $env:PGDATABASE
    .\scripts\backup\Restore-Database.ps1 -BackupFile backups\productsdb-20261126-120000Z.dump

Exit code 0 = restored and validated, 1 = failure or failed validation.
#>
param(
    [string]$BackupFile,
    [string]$TargetDatabase,
    [string]$Service = 'postgres'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'BackupCommon.ps1')
Set-Location (Get-RepoRoot)

$backupDir = 'backups'
Initialize-Log -Path (Join-Path $backupDir 'restore.log')

try {
    $settings = Get-DbSettings
    $context = New-ComposeContext -Service $Service

    if (-not $BackupFile) {
        $latest = Get-LatestBackup -BackupDir $backupDir -Database $settings.Database
        if ($null -eq $latest) {
            throw "No backup of '$($settings.Database)' found in .\backups. Run Backup-Database.ps1 first."
        }
        $BackupFile = $latest.FullName
    }
    $BackupFile = (Resolve-Path $BackupFile).Path

    if (-not $TargetDatabase) {
        $TargetDatabase = '{0}_restore_test' -f $settings.Database
    }

    $manifest = Read-Manifest -BackupFilePath $BackupFile
    $fileName = Split-Path -Leaf $BackupFile
    Write-Log ("Restoring {0} into '{1}'" -f $fileName, $TargetDatabase)

    $restoreSeconds = Restore-DatabaseBackup -Context $context -User $settings.User `
        -TargetDatabase $TargetDatabase -DumpPathInServer "/backups/$fileName"
    Write-Log ("Restore finished in {0:N1}s (this is the measured RTO of the restore step)" -f $restoreSeconds) 'OK'

    $validation = Test-RestoredDatabase -Context $context -User $settings.User -Database $TargetDatabase -Manifest $manifest

    foreach ($line in $validation.SmokeResults) { Write-Log ("Smoke: {0}" -f $line) }

    if (-not $validation.Passed) {
        foreach ($failure in $validation.Failures) { Write-Log ("VALIDATION FAILED: {0}" -f $failure) 'ERROR' }
        Write-Log 'RESULT: FAILURE (restored data does not match the backup manifest)' 'ERROR'
        exit 1
    }

    Write-Log ("Validation passed for {0} tables (row counts, checksums and sample records match)" -f @($manifest.tables).Count) 'OK'
    Write-Log ("RESULT: SUCCESS  database='{0}'  restore={1:N1}s" -f $TargetDatabase, $restoreSeconds) 'OK'
    exit 0
}
catch {
    Write-Log ("RESULT: FAILURE  {0}" -f $_.Exception.Message) 'ERROR'
    exit 1
}
