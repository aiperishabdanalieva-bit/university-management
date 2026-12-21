# Backup and recovery of the database "university".
# 1. pg_dump makes database_backup.sql
# 2. the copy is restored into a separate database "university_test"
# 3. a part of the data is deleted in "university_test" (the main database is not touched)
# 4. "university_test" is restored from the backup again
# 5. the results of restore_check.sql are compared
# The password is asked by PostgreSQL and is not saved.
param([string]$Server = 'localhost', [int]$Port = 5432, [string]$User = 'postgres',
      [string]$Bin = 'C:\Program Files\PostgreSQL\18\bin', [switch]$NoPassword, [switch]$StopAfterDamage)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$file = Join-Path $here 'database_backup.sql'
$check = Join-Path $here 'restore_check.sql'
$env:PGCLIENTENCODING = 'UTF8'
$env:PGOPTIONS = '-c client_min_messages=warning'
if (-not $NoPassword) {
    $secure = Read-Host "Password of $User" -AsSecureString
    $env:PGPASSWORD = [Net.NetworkCredential]::new('', $secure).Password
}
$conn = @('-h', $Server, '-p', $Port, '-U', $User)
function Invoke-Sql([string]$Db, [string[]]$Rest) {
    $r = & "$Bin\psql.exe" -X -q -v ON_ERROR_STOP=1 @conn -d $Db @Rest
    if ($LASTEXITCODE -ne 0) { throw "psql error in $Db" }
    $r
}
function Restore-TestDatabase {
    Invoke-Sql 'postgres' @('-c', 'DROP DATABASE IF EXISTS university_test WITH (FORCE)')
    Invoke-Sql 'postgres' @('-c', 'CREATE DATABASE university_test TEMPLATE template0 ENCODING ''UTF8''')
    Invoke-Sql 'university_test' @('-f', $file) | Out-Null
}
try {
    # the 300,000 test rows of the schema "perf" are not copied, 11_indexes.sql creates them again
    & "$Bin\pg_dump.exe" @conn -d university --format=plain --exclude-table-data='perf.*' -f $file
    if ($LASTEXITCODE -ne 0) { throw 'pg_dump error' }
    "1. Backup: $([math]::Round((Get-Item $file).Length / 1MB, 2)) MB"

    Restore-TestDatabase
    $before = Invoke-Sql 'university_test' @('-At', '-f', $check)
    '2. The copy is restored into university_test'

    Invoke-Sql 'university_test' @('-c', 'DELETE FROM uni.attendance WHERE student_id <= 200; ALTER TABLE uni.payments DISABLE TRIGGER USER; DELETE FROM uni.payments WHERE term_id = 5; ALTER TABLE uni.payments ENABLE TRIGGER USER; DROP VIEW uni.v_tuition_report')
    $damaged = Invoke-Sql 'university_test' @('-At', '-f', $check)
    '3. Data loss: ' + (Compare-Object $before $damaged | Where-Object SideIndicator -eq '=>').Count + ' values are different'
    if ($StopAfterDamage) { return }

    Restore-TestDatabase
    $restored = Invoke-Sql 'university_test' @('-At', '-f', $check)
    $source = Invoke-Sql 'university' @('-At', '-f', $check)
    $same = -not (Compare-Object $source $restored)
    "4. Recovery: the databases are equal = $same"

    # tests 19 and 20 of 13_testing.sql
    $s = if ($same) { 'PASS' } else { 'FAIL' }
    Invoke-Sql 'university' @('-c', "INSERT INTO testing.results VALUES (19, 'Backup', 'Created', 'database_backup.sql is created', 'PASS'), (20, 'Recovery', 'Data restored', 'Comparison with the source: equal = $same', '$s') ON CONFLICT (no) DO UPDATE SET actual = EXCLUDED.actual, status = EXCLUDED.status")
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    if ($NoPassword) { exit 1 }
} finally { $env:PGPASSWORD = $null; $env:PGOPTIONS = $null }
if (-not $NoPassword) { Read-Host 'Press Enter to close' | Out-Null }
