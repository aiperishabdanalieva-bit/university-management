# University Management

Database project. Aiperi Shabdanalieva, COMSE-25.

DBMS: PostgreSQL 18 (tested on 18.6). Tool: pgAdmin 4.
Help used: Claude (Anthropic), for the scripts and the text.

## What is in the folder

| Folder | Contents |
|---|---|
| sql | 13 scripts, they are run in the order of the numbers |
| backup | database_backup.sql, the script that makes and checks the backup |
| website | university portal that works with the database |
| install.ps1 | creates the database with one start |
| documentation, presentation, screenshots | report, slides and pictures, they are not in the GitHub repository |

## How to create the database

**Way 1, fast.** Right-click `install.ps1` and choose "Run with PowerShell", or run in PowerShell in this folder:

```powershell
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

Type the password of the user postgres. The script runs everything except 10_transactions.sql.

**Way 2, in pgAdmin.**

1. Open Query Tool in the database `postgres` and run `01_create_database.sql`.
2. Refresh the list, open Query Tool in the new database `university`.
3. Run files 02 – 09 and 11 – 13 one by one (Open File, then F5).

`10_transactions.sql` is run by hand: select one block and press F5. Scenario 4 and the isolation levels need two Query Tool tabs, A and B.

To start again with clean data, run the scripts again from 02. It deletes only the schema `uni` with its data.

## Backup and recovery

```powershell
powershell -ExecutionPolicy Bypass -File .\backup\backup_and_restore.ps1
```

The script makes a new `database_backup.sql`, restores it into a separate database `university_test`, deletes a part of the data there, restores it again and compares the result. It also adds tests 19 and 20 to the test table. If `university_test` already exists, it is deleted and created again.

To restore the backup on another server, first create the roles `uni_admin`, `uni_manager`, `uni_operator`, `uni_viewer` (the beginning of `12_security.sql`), and also `uni_student`, `uni_instructor`, `uni_portal` if the website was used, because they belong to the server and not to the database.

## Website (university portal)

1. Install Node.js from https://nodejs.org and create the database first.
2. Double-click `website/start_website.cmd`. The page http://localhost:3000 opens in the browser.
3. At the first start type the password of the user postgres. The portal creates an account for every student and instructor and saves the list in `website/logins.csv`.
4. Log in with a login and a password from this list. To stop the site, close the black window.

| Role | Login | What it can do |
|---|---|---|
| Student | s001, s002, ... | own timetable, grades, tuition and profile, registration for courses |
| Instructor | t001, t002, ... | own sections and timetable, grades and attendance of own students |
| Administrator | admin | all students, instructors and sections, new accounts, payments, reports, history of changes |

- Every person has a different password and can change it. The database keeps only a hash of the password. The administrator can give a new password.
- `setup.sql` creates the table `portal.accounts` and the roles `uni_student`, `uni_instructor` and `uni_portal`. The tables of the project are not changed.
- The site works with the rights of the role of the person who is logged in. For example, an instructor cannot read payments.
- Seats, prerequisites, grades and payments are checked by the database. The site checks that a person opens only own data.
- `logins.csv` contains the first passwords and is only for the demonstration. `config.json` is the connection of the site. If all passwords are lost, delete these two files and start the site again: new passwords will be created.
- The site opens only on this computer.

## Good to know

- The data is synthetic. Every run gives the same names, grades and payments.
- The roles from `12_security.sql` have no password and cannot connect. They are tested with `SET ROLE`.
- The times in the index experiment are different on every computer.
- The 300,000 rows of the index experiment are not in the backup, `11_indexes.sql` creates them again.
