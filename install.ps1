# Creates the database "university" and runs the scripts in the correct order.
# The password is typed by the user and is not saved.
# 10_transactions.sql is not included: it is run by hand, step by step, in two Query Tool tabs.
param([string]$Server = 'localhost', [int]$Port = 5432, [string]$User = 'postgres',
      [string]$Bin = 'C:\Program Files\PostgreSQL\18\bin', [switch]$NoPassword)
$ErrorActionPreference = 'Stop'
$sql = Join-Path $PSScriptRoot 'sql'
$env:PGCLIENTENCODING = 'UTF8'
$env:PGOPTIONS = '-c client_min_messages=warning'
$conn = @('-X', '-q', '-v', 'ON_ERROR_STOP=1', '-h', $Server, '-p', $Port, '-U', $User)
if (-not $NoPassword) {
    $secure = Read-Host "Password of $User" -AsSecureString
    $env:PGPASSWORD = [Net.NetworkCredential]::new('', $secure).Password
}
try {
    $exists = & "$Bin\psql.exe" @conn -d postgres -At -c "SELECT 1 FROM pg_database WHERE datname = 'university'"
    if ($LASTEXITCODE -ne 0) { throw 'Cannot connect. Check the password and that PostgreSQL is running.' }
    if ($exists) { throw 'The database "university" already exists. Nothing was changed.' }
    foreach ($f in Get-ChildItem $sql -Filter '*.sql' | Sort-Object Name) {
        if ($f.Name -like '10_*') { continue }
        $db = if ($f.Name -like '01_*') { 'postgres' } else { 'university' }
        "Running $($f.Name)"
        & "$Bin\psql.exe" @conn -d $db -o NUL -f $f.FullName
        if ($LASTEXITCODE -ne 0) { throw "Error in $($f.Name)" }
    }
    & "$Bin\psql.exe" @conn -d university -c 'SELECT status, COUNT(*) AS tests FROM testing.results GROUP BY status'
    'Ready. Open pgAdmin and refresh the list of databases.'
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    if ($NoPassword) { exit 1 }
} finally { $env:PGPASSWORD = $null; $env:PGOPTIONS = $null }
if (-not $NoPassword) { Read-Host 'Press Enter to close' | Out-Null }
