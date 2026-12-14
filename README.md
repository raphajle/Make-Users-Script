# Make-Users-Script

This repository contains two Windows tools:

- `Make-Users-Script.ps1`: an interactive Active Directory user manager.
- `MapUserFolder.cmd`: a logon script that maps a shared user folder to a drive.

## Requirements

For `Make-Users-Script.ps1`:

- Windows PowerShell with the Active Directory PowerShell module (RSAT / AD DS
  tools).
- Run PowerShell as Administrator with an account permitted to manage the target users and OUs.
- Network access to the target Active Directory domain.
- An interactive PowerShell terminal session for numbered menus and selections.

For `MapUserFolder.cmd`, use Windows Command Prompt and ensure the SMB share is
reachable with the required share and NTFS permissions.

## Active Directory user manager

At startup, the PowerShell script detects the local computer's domain and
asks whether to use it with a `Y/N` prompt. Enter `Y`/`Yes` to use the detected
domain or `N`/`No` to enter another domain; other responses are rejected and
prompted again. If detection fails, enter the domain name and extension at the
prompts. **Switch Target Domain** repeats this process.

The main menu and action menus are numbered terminal lists. Enter a menu number
to select it; enter 0 or press Enter to cancel. Cancelling the main menu
redisplays it; the script exits only when **Exit** is chosen. Cancelling a
submenu returns to the main menu. Text values such as paths, names, passwords,
and search terms remain regular prompts. The terminal is cleared before each
main-menu display.

### Add users

Choose **Manage Users**, then select **Add or update users from CSV** or **Add
users automatically**. Select the default target OU from the numbered terminal
list, or choose to create a new OU. CSV rows can choose different OUs.

#### CSV import format

Use the following columns. `Username` is required for every row. `Password` is
required for new accounts and optional for existing accounts. The logon script,
OU, first name, and last name are optional:

```csv
Username,Password,LogonScript,OU,FirstName,LastName
amartin,ReplaceWithAUniquePassword,MapUserFolder.cmd,Students,Alex,Martin
jlee,ReplaceWithAUniquePassword,,"OU=Sales,DC=example,DC=com",Jamie,Lee
```

- Without first and last names, the username is used as the display name.
- `LogonScript` must contain `.bat` or `.cmd` (case-insensitive). The check is
  a substring check: it does not verify the file path or parse arguments.
  Values may include a path and trailing command-line arguments; the entire
  value is stored in the account's script-path field. Blank means no logon
  script for a new user.
- `OU` accepts a simple OU name, an existing relative OU path such as `Students/Grade1` (slash or backslash separators), or an existing distinguished name (DN). For a new account, a blank value uses the selected default OU; for an existing account, blank leaves its OU unchanged.
- A missing simple OU name is created directly under the domain. Hierarchical paths and DNs must already exist. Duplicate simple OU names are ambiguous; use a path or DN to identify the OU.
- `SamAccountName` is accepted as an alias for `Username`; `Logon_Script` and `ScriptPath` are accepted aliases for `LogonScript`.
- Legacy CSVs with `FirstName,LastName,SamAccountName,Password` and an optional fifth `OU` column are supported, including headerless legacy files.

For each CSV row, the workflow looks up the account by username. If it does not
exist, the script creates it; if it exists, the script updates only nonblank
fields. For new accounts, a password is required and blank first/last names
default the display name to the username. For existing accounts, a blank
password, name, logon script, or OU leaves that value unchanged. Use `CLEAR` in
`LogonScript` to remove an existing account's logon script. `CLEAR` is not valid
for a new account. Rows with a missing username, missing new-account password,
a logon-script value without `.bat` or `.cmd`, or an unresolved OU are skipped
with a warning. Lookup and account-operation errors are reported as failed or
partial outcomes rather than being treated as missing users. The workflow asks
whether new accounts must change their password at next logon.

After import, a terminal report lists each row's outcome and details, then
shows counts for created, updated, partial, failed, and skipped rows. Existing
account updates can be partial if one operation succeeds before a later
operation fails. Press Enter to return to the menu.

#### Automatic username generation

Choose a user count, a username prefix (defaults to the selected OU name), and
a password entered as a secure prompt. Usernames are numbered with three digits
(for example, `Students001`). The workflow also prompts for an optional
logon-script path containing `.bat` or `.cmd` (with optional arguments) and can
open the machine's `\\<COMPUTERNAME>\netlogon` share in Explorer.

#### CSV passwords and templates

Passwords in import files are plain text. Protect these files and remove them
when no longer needed. **Export CSV Model / Template** creates
`newusers_template.csv` in the current directory by default, adds the `.csv`
extension if needed, creates a missing parent directory, and offers to open the
file. Fill in unique passwords before importing.

The CSV from **List and Export Existing Users** is a useful starting point for
updates. It includes a blank `Password` column because Active Directory does not
allow passwords to be exported. Blank fields leave existing settings unchanged.

From **Manage Users**, choose **Edit one user** to search and select a single
account in a numbered terminal list. Blank prompts keep the current value. It
can change display name, first name, last name, and logon script; enable or
disable the account; set either “must change password at next logon” or
“password never expires”; and reset the password. Enter `CLEAR` to remove the
logon script. Logon-script values must contain `.bat` or `.cmd`; the user
manager stores the value but does not check the target file or parse optional
arguments.

### List and export users

**List and Export Existing Users** can list users in a selected OU (or the
entire domain) or search the whole domain by username, given name, surname, or
display name. OU choices and matching users appear in numbered terminal lists.
Select multiple users by entering comma-separated numbers (such as `1,3`); only
selected users are exported to UTF-8 CSV. Results include username, display
name, OU, logon script, account status, password-expiration setting, and UPN.
The export includes a blank `Password` field for use with the add/update workflow.

### Main menu

- **Manage Users** — add or update users from CSV, add users automatically, or
  edit one user.
- **List and Export Existing Users** — browse by OU or search, then optionally
  export selected users.
- **Export CSV Model / Template** — generate the add/edit CSV model.
- **Switch Target Domain** — select the domain for subsequent operations.
- **Exit**.

## Map user folders at logon

`MapUserFolder.cmd` maps a shared folder on a file server to a drive letter. The
server path must be relative to the server and include the SMB share name. For
example, `UserFolders\Campus\Students` maps to
`\\CCH-SRV\UserFolders\Campus\Students`.

From Command Prompt, change to the directory containing the script and run it
with the server name, server path, and optionally a drive letter:

```cmd
MapUserFolder.cmd CCH-SRV UserFolders\Campus\Students Y:
MapUserFolder.cmd CCH-SRV "UserFolders\%USERNAME%"
```

- The server name is optional and defaults to `CCH-SRV`. Because the path is
  the second argument, pass an empty first argument to use the default:
  `MapUserFolder.cmd "" UserFolders\Sales`.
- The server path is required and may use forward or backslashes.
- The drive letter is optional and defaults to `Z:`.
- If the drive letter is already in use, the script attempts to remove its
  existing mapping before mapping the new path. The mapping is non-persistent.
- The script logs the target and `net use` results to
  `%TEMP%\MapUserFolder.log`. A mapping failure is logged and does not block
  logon; a missing required path exits with code 1.
- Show usage with `MapUserFolder.cmd help`, `MapUserFolder.cmd -h`,
  `MapUserFolder.cmd --help`, or `MapUserFolder.cmd /?`.
- Open the log in the default application with `MapUserFolder.cmd debug`,
  `MapUserFolder.cmd -d`, `MapUserFolder.cmd --debug`, or `MapUserFolder.cmd /d`.
  These options must be the first argument and the log must already exist.

The target share must be reachable and the user must have the required share
and NTFS permissions.

## Run the PowerShell user manager

Open an elevated PowerShell window, change to the directory containing the script, and run:

```powershell
.\Make-Users-Script.ps1
```
