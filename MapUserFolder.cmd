@echo off
rem ============================================================================
rem Script Name  : MapUserFolder.cmd
rem Purpose      : Pure DOS/CMD logon script (no PowerShell, no WMIC, no net user)
rem                that maps a network drive to a user's folder structured as:
rem                \\<FILESERVER>\<SHARENAME>\<CURR_YEAR>\<OU_PATH>\<DISPLAY_NAME>
rem
rem Arguments    : %~1 - Optional OU path (e.g., "Campus\Students" or "Sales").
rem                     Forward slashes (/) are automatically converted to (\).
rem                     If omitted or empty, defaults to "Users".
rem                %~2 - Optional Display Name (e.g., "Jean Baptiste").
rem                     If omitted or empty, defaults directly to %USERNAME%.
rem
rem Example AD scriptPath values:
rem   MapUserFolder.cmd "Campus\Students" "Jean Baptiste"
rem   MapUserFolder.cmd "Sales"
rem   MapUserFolder.cmd "" "Marie Pierre"
rem   MapUserFolder.cmd
rem
rem Note         : Windows maps drives over SMB/UNC rather than from a local
rem                C:\ path on a client PC. Ensure the target folder on the
rem                server is shared and has proper NTFS/Share permissions.
rem ============================================================================

rem Enable command extensions for enhanced FOR, IF, and string manipulation
setlocal EnableExtensions

rem ----------------------------------------------------------------------------
rem SECTION 1: CONFIGURATION
rem Update these values to match your environment before placing the script in
rem NETLOGON or SYSVOL\...\scripts.
rem ----------------------------------------------------------------------------

rem Name or IP address of the file server hosting the shared user folders
set "FILESERVER=YOUR-SERVER-NAME"

rem Name of the SMB share on FILESERVER (e.g., if C:\UserFolders is shared as
rem UserFolders, this becomes \\FILESERVER\UserFolders)
set "SHARENAME=UserFolders"

rem Drive letter to assign to the mapped network folder (must include colon)
set "DRIVELETTER=Z:"

rem Path to the per-user log file written locally on the client workstation
rem in the current user's temporary directory (%TEMP%)
set "LOGFILE=%TEMP%\MapUserFolder.log"

rem Write a session header with date, time, domain, and username to the log
echo ======================================================== >> "%LOGFILE%"
echo %DATE% %TIME% - Starting logon drive map for %USERDOMAIN%\%USERNAME% >> "%LOGFILE%"

rem ----------------------------------------------------------------------------
rem SECTION 2: EXTRACT THE 4-DIGIT CURRENT YEAR FROM %DATE%
rem Uses substring slicing on the built-in %DATE% environment variable.
rem %DATE:~-4% extracts the last 4 characters (e.g., "Sun 11/29/2026" -> "2026").
rem NOTE: If your system's regional format puts the year first (e.g.,
rem "2026-11-29"), change %DATE:~-4% to %DATE:~0,4%.
rem ----------------------------------------------------------------------------
set "CURR_YEAR=%DATE:~-4%"
echo Current Year: %CURR_YEAR% >> "%LOGFILE%"

rem ----------------------------------------------------------------------------
rem SECTION 3: RESOLVE THE OU PATH (%~1)
rem Uses the first command-line argument passed in AD's scriptPath attribute.
rem Defaults to "Users" if no argument was supplied.
rem ----------------------------------------------------------------------------

rem %~1 retrieves argument 1 and strips surrounding double quotes if present
set "OU_PATH=%~1"

if defined OU_PATH (
    rem Normalize any forward slashes to Windows backslashes for UNC paths
    set "OU_PATH=%OU_PATH:/=\%"
) else (
    rem Default OU subfolder name when no OU argument is passed
    set "OU_PATH=Users"
)

rem ----------------------------------------------------------------------------
rem SECTION 4: RESOLVE THE DISPLAY NAME (%~2)
rem Uses the second command-line argument passed in AD's scriptPath attribute.
rem Defaults directly to %USERNAME% if no display name argument was supplied.
rem ----------------------------------------------------------------------------

rem %~2 retrieves argument 2 and strips surrounding double quotes if present
set "DISPLAY_NAME=%~2"

if not defined DISPLAY_NAME (
    set "DISPLAY_NAME=%USERNAME%"
)

rem Trim any leading spaces from DISPLAY_NAME and OU_PATH before building path
for /f "tokens=* delims= " %%S in ("%DISPLAY_NAME%") do set "DISPLAY_NAME=%%S"
for /f "tokens=* delims= " %%S in ("%OU_PATH%") do set "OU_PATH=%%S"

rem ----------------------------------------------------------------------------
rem SECTION 5: BUILD TARGET UNC PATH AND MAP THE DRIVE
rem Constructs the full UNC path and maps DRIVELETTER to it. If DRIVELETTER
rem is already in use, disconnects it first so the logon mapping succeeds cleanly.
rem ----------------------------------------------------------------------------
set "TARGET_UNC=\\%FILESERVER%\%SHARENAME%\%CURR_YEAR%\%OU_PATH%\%DISPLAY_NAME%"
echo Target Path: %TARGET_UNC% >> "%LOGFILE%"

rem Check if the drive letter currently exists/is mapped
if exist "%DRIVELETTER%\" (
    echo Existing mapping found on %DRIVELETTER%. Removing before remapping... >> "%LOGFILE%"
    net use %DRIVELETTER% /delete /yes >> "%LOGFILE%" 2>&1
)

rem Map the network drive without persisting across reboots (/persistent:no),
rem since logon scripts re-apply the mapping on each logon
net use %DRIVELETTER% "%TARGET_UNC%" /persistent:no >> "%LOGFILE%" 2>&1

rem Check exit code of "net use" (0 = success, non-zero = failure)
if %ERRORLEVEL% EQU 0 (
    echo SUCCESS: Mapped %DRIVELETTER% to "%TARGET_UNC%" >> "%LOGFILE%"
) else (
    echo ERROR: Failed to map %DRIVELETTER% to "%TARGET_UNC%" ^(Code %ERRORLEVEL%^). >> "%LOGFILE%"
    echo Check that the folder exists, the share is reachable, and permissions are set. >> "%LOGFILE%"
)

rem Restore environment variables and exit cleanly with code 0 so logon is not blocked
endlocal
exit /b 0