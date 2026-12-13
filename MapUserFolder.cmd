@echo off
rem ============================================================================
rem Script Name  : MapUserFolder.cmd
rem Purpose      : Pure DOS/CMD logon script (no PowerShell, no WMIC, no net user)
rem                that maps a drive to a path on a file server:
rem                \\<SERVER_NAME>\<SERVER_PATH>
rem
rem Arguments    : %~1 - Optional server name or IP address; defaults to CCH-SRV.
rem                %~2 - Required path on the server, including the share name
rem                     (e.g., "UserFolders\Campus\Students"). Forward slashes
rem                     are converted to backslashes. If omitted, the script
rem                     exits with code 1.
rem                %~3 - Optional drive letter to map (e.g., "Y:"); defaults
rem                     to "Z:".
rem                Help : Use help, -h, --help, or /? as the first argument.
rem                Debug: Use debug, -d, --debug, or /d as the first argument
rem                     to open the client log in the default application.
rem
rem Examples:
rem   MapUserFolder.cmd "CCH-SRV" "UserFolders\Campus\Students" "Y:"
rem   MapUserFolder.cmd "CCH-SRV" "UserFolders\%USERNAME%"
rem   MapUserFolder.cmd "" "UserFolders\Sales"
rem   MapUserFolder.cmd --help
rem   MapUserFolder.cmd --debug
rem
rem Note         : Windows maps drives over SMB/UNC rather than from a local
rem                C:\ path on a client PC. Ensure the target folder on the
rem                server is shared and has proper NTFS and share permissions.
rem ============================================================================

if /i "%~1"=="help" goto :HELP
if /i "%~1"=="-h" goto :HELP
if /i "%~1"=="--help" goto :HELP
if "%~1"=="/?" goto :HELP

if "%~1"=="debug" goto :DEBUG
if "%~1"=="-d" goto :DEBUG
if "%~1"=="--debug" goto :DEBUG
if "%~1"=="/d" goto :DEBUG


rem Enable command extensions for enhanced FOR, IF, and string manipulation
setlocal EnableExtensions

rem ----------------------------------------------------------------------------
rem SECTION 1: RESOLVE THE SERVER NAME
rem The first argument overrides the default server name.
rem ----------------------------------------------------------------------------

rem Name or IP address of the file server hosting the shared user folders
set "FILESERVER=%~1"
if not defined FILESERVER (
    set "FILESERVER=CCH-SRV"
)

rem ----------------------------------------------------------------------------
rem SECTION 2: RESOLVE THE REQUIRED SERVER PATH (%~2)
rem This path is relative to the server and must include the share name.
rem ----------------------------------------------------------------------------

set "OU_PATH=%~2"
if not defined OU_PATH (
    echo "No server path supplied." >> "%LOGFILE%"
    exit /b 1
)

rem ----------------------------------------------------------------------------
rem SECTION 3: RESOLVE THE DRIVE LETTER (%~3)
rem ----------------------------------------------------------------------------
rem Drive letter to assign to the mapped network folder (must include colon)
set "DRIVELETTER=%~3"
if not defined DRIVELETTER (
    set "DRIVELETTER=Z:"
)

rem ----------------------------------------------------------------------------
rem SECTION 4: SET UP THE CLIENT-SIDE LOG
rem ----------------------------------------------------------------------------
rem Path to the per-user log file written locally on the client workstation
rem in the current user's temporary directory (%TEMP%)
set "LOGFILE=%TEMP%\MapUserFolder.log"

rem Write a session header with date, time, domain, and username to the log
echo ======================================================== >> "%LOGFILE%"
echo %DATE% %TIME% - Starting logon drive map for %USERDOMAIN%\%USERNAME% >> "%LOGFILE%"

rem Trim leading spaces from the server name and server path before building the UNC path
for /f "tokens=* delims= " %%S in ("%FILESERVER%") do set "FILESERVER=%%S"
for /f "tokens=* delims= " %%S in ("%OU_PATH%") do set "OU_PATH=%%S"

rem ----------------------------------------------------------------------------
rem SECTION 5: BUILD THE UNC PATH AND MAP THE DRIVE
rem If the drive letter is already in use, disconnect it before mapping.
rem ----------------------------------------------------------------------------
set "TARGET_UNC=\\%FILESERVER%\%OU_PATH%"
rem Normalize any forward slashes to Windows backslashes for UNC paths
set "TARGET_UNC=%TARGET_UNC:/=\%"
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

rem After a mapping attempt, return code 0 so a mapping failure does not block logon.
rem (A missing required path exits earlier with code 1.)
endlocal
exit /b 0

:HELP
echo Usage: %~nx0 [SERVER_NAME] SERVER_PATH [DRIVE_LETTER]
echo.
echo Map a shared folder on a file server to a drive letter.
echo.
echo Arguments:
echo   SERVER_NAME   Optional server name or IP address (default: CCH-SRV).
echo   SERVER_PATH   Required path relative to the server, including the share.
echo   DRIVE_LETTER  Optional drive letter to map (default: Z:).
echo.
echo Help flags: help, -h, --help, /?
echo Debug flags: debug, -d, --debug, /d
echo Debug opens the client log in the default application.
echo.
echo Examples:
echo   %~nx0 CCH-SRV UserFolders\Campus\Students Y:
echo   %~nx0 CCH-SRV UserFolders\%%USERNAME%%
echo   %~nx0 "" UserFolders\Sales
exit /b 0


:DEBUG
start "" "%TEMP%\MapUserFolder.log"
exit /b 0