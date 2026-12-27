# Connection settings for the backup scripts. DEV VALUES ONLY: they match the throw-away
# database in docker-compose.yml. Real credentials must never be written in a committed file.
#
# Use it with a leading dot, in the PowerShell window where you run the scripts:
#     . .\scripts\backup\env.example.ps1
# Or copy it to env.local.ps1 (git-ignored) and put your own values there.
$env:PGUSER = "postgres"
$env:PGPASSWORD = "postgres"
$env:PGDATABASE = "productsdb"
