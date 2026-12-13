<#
.SYNOPSIS
    Interactive Active Directory user manager for CSV and manual user workflows.
.DESCRIPTION
    Uses the ActiveDirectory module to add users from CSV or automatic username
    generation, edit one user interactively or many users from CSV, list and export
    users, generate an add/edit CSV template, and switch the target domain.

    Add CSV columns: Username and Password are required. LogonScript and OU are
    optional; FirstName and LastName are optional. LogonScript accepts .bat/.cmd.
    Edit CSV columns: Username identifies the existing account; Password,
    LogonScript, and OU are optional. Blank values keep current settings and
    LogonScript=CLEAR removes the current logon script. CSV edits do not rename
    usernames.

    OU values can be a simple OU name, a relative OU path using slash or
    backslash separators, or an OU distinguished name. Missing simple OU names
    are created directly under the domain; missing paths and distinguished names
    are not created.

    CSV passwords are plain text. Protect import files and remove them when no
    longer needed. Existing-user exports include a blank Password column because
    Active Directory does not expose users' passwords.
#>

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-Pause-OnError {
    param(
        [string]$Message,
        [switch]$ExitAfterPause,
        [int]$ExitCode = 1
    )

    if (-not [string]::IsNullOrWhiteSpace($Message)) {
        Write-Warning $Message
    }

    if ($Host.Name -eq 'ConsoleHost') {
        Write-Host "Press any key to continue..." -ForegroundColor Yellow
        $null = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
    }
    else {
        Read-Host "Press Enter to continue..." | Out-Null
    }

    if ($ExitAfterPause) {
        exit $ExitCode
    }
}

# 1. Verify Administrator privileges
$currentPrincipal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Invoke-Pause-OnError -Message "Access denied. Please run PowerShell as Administrator." -ExitAfterPause -ExitCode 1
}

# 2. Load ActiveDirectory module
if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
    Invoke-Pause-OnError -Message "The 'ActiveDirectory' PowerShell module is not installed (RSAT / AD DS tools required)." -ExitAfterPause -ExitCode 1
}
try {
    Import-Module ActiveDirectory -ErrorAction Stop
}
catch {
    Invoke-Pause-OnError -Message "Failed to load the ActiveDirectory module: $($_.Exception.Message)" -ExitAfterPause -ExitCode 1
}

# 3. Resolve domain details (auto-detect with manual fallback)
function Get-TargetDomainContext {
    try {
        $dom = Get-ADDomain -Current LocalComputer
        Write-Host "Detected AD Domain: $($dom.DNSRoot) ($($dom.DistinguishedName))" -ForegroundColor Cyan
        $useDetected = Read-Host "Use this domain? [Y/n]"
        if ($useDetected -match '^(N|No)$') {
            throw "Manual domain requested."
        }
        return [PSCustomObject]@{
            DnsRoot           = $dom.DNSRoot
            DistinguishedName = $dom.DistinguishedName
            Server            = $dom.DNSRoot
        }
    }
    catch {
        $domainName = (Read-Host 'Enter domain name (e.g. "canado" or "example")').Trim()
        $ext        = (Read-Host 'Enter domain extension (e.g. "edu", "ht", "com")').Trim().TrimStart('.')
        $dnsRoot    = "$domainName.$ext"
        $dcParts    = ($dnsRoot -split '\.') | ForEach-Object { "DC=$_" }
        return [PSCustomObject]@{
            DnsRoot           = $dnsRoot
            DistinguishedName = ($dcParts -join ',')
            Server            = $dnsRoot
        }
    }
}

function Get-TargetOUByName {
    param(
        [Parameter(Mandatory)] [string]$OuName,
        [Parameter(Mandatory)] [string]$DomainDN,
        [Parameter(Mandatory)] [string]$Server
    )

    if ($OuName -match '^OU=') {
        return Get-ADOrganizationalUnit -Identity $OuName -Server $Server -ErrorAction SilentlyContinue
    }

    $normalizedOuPath = $OuName.Replace('\', '/').Trim('/')
    $ouMatches = @(Get-ADOrganizationalUnit -Filter * -SearchBase $DomainDN -Server $Server -Properties CanonicalName |
        Where-Object {
            if ($normalizedOuPath.Contains('/')) {
                $canonicalParts = ([string]$_.CanonicalName -split '/')
                if ($canonicalParts.Count -gt 1) {
                    ($canonicalParts[1..($canonicalParts.Count - 1)] -join '/') -eq $normalizedOuPath
                }
                else {
                    $false
                }
            }
            else {
                $_.Name -eq $normalizedOuPath
            }
        })
    if ($ouMatches.Count -gt 1) {
        throw "Multiple OUs named '$OuName' were found. Specify the OU's distinguished name."
    }
    if ($ouMatches.Count -eq 1) {
        return $ouMatches[0]
    }

    return $null
}

function Invoke-Ensure-TargetOU {
    param(
        [Parameter(Mandatory)] [string]$OuName,
        [Parameter(Mandatory)] [string]$DomainDN,
        [Parameter(Mandatory)] [string]$Server
    )

    $ouObj = Get-TargetOUByName -OuName $OuName -DomainDN $DomainDN -Server $Server

    if ($ouObj) {
        Write-Host "OU found: $($ouObj.DistinguishedName)" -ForegroundColor Green
        return $ouObj
    }

    if ($OuName -match '^OU=' -or $OuName.Replace('\', '/').Contains('/')) {
        throw "OU '$OuName' was not found. Only a simple OU name can be created automatically."
    }

    $directDN = "OU=$OuName,$DomainDN"
    Write-Host "OU '$OuName' not found. Creating '$directDN'..." -ForegroundColor Yellow
    $ouObj = New-ADOrganizationalUnit -Name $OuName -Path $DomainDN -Server $Server -PassThru
    Write-Host "Created OU: $($ouObj.DistinguishedName)" -ForegroundColor Green
    return $ouObj
}

# Reuse OU lookups during a CSV batch and resolve/create each destination once.
function Get-CachedTargetOU {
    param(
        [Parameter(Mandatory)][string]$OuName,
        [Parameter(Mandatory)]$DomainCtx,
        [Parameter(Mandatory)][hashtable]$Cache
    )

    if (-not $Cache.ContainsKey($OuName)) {
        $Cache[$OuName] = Invoke-Ensure-TargetOU -OuName $OuName -DomainDN $DomainCtx.DistinguishedName -Server $DomainCtx.Server
    }

    return $Cache[$OuName]
}

function Test-LogonScriptName {
    param(
        [string]$ScriptName,
        [switch]$AllowClear
    )

    if ([string]::IsNullOrWhiteSpace($ScriptName)) {
        return $true
    }
    if ($AllowClear -and $ScriptName -ieq 'CLEAR') {
        return $true
    }

    return $ScriptName -match '\.(bat|cmd)$'
}

function Get-LogonScriptChoice {
    $openNetlogon = Read-Host "Open \\$env:COMPUTERNAME\netlogon in Explorer? [y/N]"
    if ($openNetlogon -match '^(Y|Yes)$') {
        $netlogonPath = "\\$env:COMPUTERNAME\netlogon"
        if (Test-Path $netlogonPath) {
            Start-Process explorer.exe $netlogonPath
        }
        else {
            Invoke-Pause-OnError -Message "Path '$netlogonPath' is not accessible on this machine."
        }
    }

    while ($true) {
        $scriptName = (Read-Host 'Enter logon script filename (.bat/.cmd, or leave blank to skip)').Trim()
        if ([string]::IsNullOrWhiteSpace($scriptName)) {
            return $null
        }
        if (Test-LogonScriptName -ScriptName $scriptName) {
            return $scriptName
        }
        Invoke-Pause-OnError -Message "Logon script must end with .bat or .cmd (or be left blank)."
    }
}

function Set-UserAccountChanges {
    param(
        [Parameter(Mandatory)][string]$Identity,
        [Parameter(Mandatory)][string]$Server,
        [hashtable]$Attributes = @{},
        [string]$Password
    )

    if ($Attributes.Count -gt 0) {
        $setParams = @{ Identity = $Identity; Server = $Server }
        foreach ($attribute in $Attributes.Keys) {
            $setParams[$attribute] = $Attributes[$attribute]
        }
        Set-ADUser @setParams
    }

    if (-not [string]::IsNullOrWhiteSpace($Password)) {
        $securePassword = ConvertTo-SecureString $Password -AsPlainText -Force
        Set-ADAccountPassword -Identity $Identity -Server $Server -NewPassword $securePassword -Reset
    }
}

function Invoke-Apply-UserOptions {
    param(
        [Parameter(Mandatory)] [string]$Identity,
        [Parameter(Mandatory)] [string]$Server,
        [string]$LogonScript,
        [bool]$ChangePasswordAtNextLogon,
        [bool]$PasswordNeverExpires
    )

    $attributes = @{
        ChangePasswordAtLogon = $ChangePasswordAtNextLogon
        PasswordNeverExpires  = $PasswordNeverExpires
    }
    if (-not [string]::IsNullOrWhiteSpace($LogonScript)) {
        $attributes['ScriptPath'] = $LogonScript
    }

    Set-UserAccountChanges -Identity $Identity -Server $Server -Attributes $attributes
}

function New-UserAccount {
    param(
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][System.Security.SecureString]$Password,
        [Parameter(Mandatory)][string]$TargetOuDN,
        [Parameter(Mandatory)]$DomainCtx,
        [string]$FirstName,
        [string]$LastName
    )

    $newUserParams = @{
        Name              = $Username
        DisplayName       = $DisplayName
        SamAccountName    = $Username
        UserPrincipalName = "$Username@$($DomainCtx.DnsRoot)"
        Path              = $TargetOuDN
        Server            = $DomainCtx.Server
        AccountPassword   = $Password
        Enabled           = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($FirstName)) { $newUserParams['GivenName'] = $FirstName }
    if (-not [string]::IsNullOrWhiteSpace($LastName)) { $newUserParams['Surname'] = $LastName }

    New-ADUser @newUserParams | Out-Null
}

# Normalize current and legacy CSV headers to the same fields for both workflows.
function Import-UserCsvRows {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "CSV file not found: $Path"
    }

    $rawLines = @(Get-Content -LiteralPath $Path | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($rawLines.Count -eq 0) {
        throw "CSV file is empty: $Path"
    }

    $sample = $rawLines[0] | ConvertFrom-Csv -Header 'Column1','Column2','Column3','Column4','Column5','Column6'
    $headerNames = @($sample.PSObject.Properties | ForEach-Object {
        ([string]$_.Value -replace '[^a-zA-Z0-9]', '').ToLowerInvariant()
    })
    $knownHeaders = @('username', 'samaccountname', 'firstname', 'lastname', 'password', 'logonscript', 'scriptpath', 'ou')
    $headerMatches = @($headerNames | Where-Object { $_ -in $knownHeaders })

    if ($headerMatches.Count -ge 2) {
        $rows = @(Import-Csv -LiteralPath $Path)
    }
    else {
        $rows = @(Import-Csv -LiteralPath $Path -Header 'FirstName','LastName','SamAccountName','Password','OU')
    }
    if ($rows.Count -eq 0) {
        throw "CSV file contains no user rows: $Path"
    }

    foreach ($row in $rows) {
        $values = [ordered]@{
            Username    = ''
            Password    = ''
            LogonScript = ''
            OU          = ''
            FirstName   = ''
            LastName    = ''
        }
        $seenColumns = @{}

        foreach ($property in $row.PSObject.Properties) {
            $normalizedName = ([string]$property.Name -replace '[^a-zA-Z0-9]', '').ToLowerInvariant()
            $targetName = switch ($normalizedName) {
                { $_ -in @('username', 'samaccountname') } { 'Username'; break }
                'password' { 'Password'; break }
                { $_ -in @('logonscript', 'scriptpath') } { 'LogonScript'; break }
                { $_ -in @('ou', 'organizationalunit') } { 'OU'; break }
                'firstname' { 'FirstName'; break }
                'lastname' { 'LastName'; break }
                default { $null }
            }

            if ($targetName) {
                if ($seenColumns.ContainsKey($targetName)) {
                    throw "CSV contains more than one column for '$targetName'."
                }
                $seenColumns[$targetName] = $true
                $values[$targetName] = [string]$property.Value
            }
        }

        [PSCustomObject]$values
    }
}

function Invoke-ExportCsvTemplateWorkflow {
    Write-Host "`n--- Export CSV User Add/Edit Model ---" -ForegroundColor Cyan
    $defaultPath = Join-Path -Path (Get-Location).Path -ChildPath "newusers_template.csv"
    $outPathInput = (Read-Host "Enter output CSV file path [default: $defaultPath]").Trim('"').Trim()
    $outPath = if ([string]::IsNullOrWhiteSpace($outPathInput)) { $defaultPath } else { $outPathInput }

    if ($outPath -notmatch '\.csv$') {
        $outPath = "$outPath.csv"
    }

    $parentDir = Split-Path -Path $outPath -Parent
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path -LiteralPath $parentDir)) {
        New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
    }

    $templateRows = @(
        [PSCustomObject][ordered]@{
            Username    = 'jbaptiste'
            Password    = ''
            LogonScript = ''
            OU          = 'Students'
            FirstName   = 'Jean'
            LastName    = 'Baptiste'
        },
        [PSCustomObject][ordered]@{
            Username    = 'mpierre'
            Password    = ''
            LogonScript = ''
            OU          = 'Sales'
            FirstName   = 'Marie'
            LastName    = 'Pierre'
        }
    )

    try {
        $templateRows | Export-Csv -LiteralPath $outPath -NoTypeInformation -Encoding UTF8
        Write-Host "CSV model created at '$outPath'." -ForegroundColor Green
        Write-Host "Columns: Username, Password, LogonScript, OU, FirstName, LastName. For editing, Username identifies the existing account; blank values keep its current settings and LogonScript can be set to CLEAR." -ForegroundColor Yellow

        $openFile = Read-Host "Open the CSV template now? [y/N]"
        if ($openFile -match '^(Y|Yes)$') {
            Start-Process -FilePath $outPath
        }
    }
    catch {
        Invoke-Pause-OnError -Message "Failed to create CSV model: $($_.Exception.Message)"
    }
}

function Invoke-CreateUsersWorkflow {
    param([Parameter(Mandatory)] $DomainCtx)

    $ouName = (Read-Host 'Enter target OU name (e.g. "Students", "Sales")').Trim()
    if ([string]::IsNullOrWhiteSpace($ouName)) {
        Invoke-Pause-OnError -Message "OU name cannot be empty."
        return
    }

    try {
        $ouObj = Invoke-Ensure-TargetOU -OuName $ouName -DomainDN $DomainCtx.DistinguishedName -Server $DomainCtx.Server
    }
    catch {
        Invoke-Pause-OnError -Message "Failed to verify or create OU '$ouName': $($_.Exception.Message)"
        return
    }

    $mustChangeInput = Read-Host "User must change password at next logon? [y/N]"
    $mustChange      = $mustChangeInput -match '^(Y|Yes)$'
    $neverExpires    = $false

    $csvPathInput = (Read-Host 'Enter full CSV path (columns: Username,Password,LogonScript,OU; optional FirstName and LastName) or leave blank for auto-generate').Trim('"').Trim()

    if (-not [string]::IsNullOrWhiteSpace($csvPathInput)) {
        try {
            $rows = @(Import-UserCsvRows -Path $csvPathInput)
        }
        catch {
            Invoke-Pause-OnError -Message "Failed to read CSV file '$csvPathInput': $($_.Exception.Message)"
            return
        }

        $ouCache = @{}
        $ouCache[$ouName] = $ouObj
        foreach ($row in $rows) {
            $fn = ([string]$row.FirstName).Trim()
            $ln = ([string]$row.LastName).Trim()
            $sam = ([string]$row.Username).Trim()
            $rowpwd = [string]$row.Password
            $rowLogonScript = ([string]$row.LogonScript).Trim()
            if ([string]::IsNullOrWhiteSpace($sam) -or [string]::IsNullOrWhiteSpace($rowpwd)) {
                Write-Warning "Skipping a CSV row with an empty username or password."
                continue
            }
            if (-not (Test-LogonScriptName -ScriptName $rowLogonScript)) {
                Write-Warning "Skipping user '$sam' because logon script '$rowLogonScript' must end with .bat or .cmd."
                continue
            }

            $rowOuName = ([string]$row.OU).Trim()
            $targetOuName = if ([string]::IsNullOrWhiteSpace($rowOuName)) { $ouName } else { $rowOuName }
            try {
                $rowOu = Get-CachedTargetOU -OuName $targetOuName -DomainCtx $DomainCtx -Cache $ouCache
            }
            catch {
                Write-Warning "Skipping user '$sam' because OU '$targetOuName' could not be resolved: $($_.Exception.Message)"
                continue
            }

            if (Get-ADUser -Identity $sam -Server $DomainCtx.Server -ErrorAction SilentlyContinue) {
                Write-Warning "User '$sam' already exists. Skipping."
                continue
            }

            try {
                $securePwd = ConvertTo-SecureString $rowpwd -AsPlainText -Force
                $display = "$fn $ln".Trim()
                if ([string]::IsNullOrWhiteSpace($display)) {
                    $display = $sam
                }

                New-UserAccount -Username $sam -DisplayName $display -FirstName $fn -LastName $ln -Password $securePwd -TargetOuDN $rowOu.DistinguishedName -DomainCtx $DomainCtx
            }
            catch {
                Invoke-Pause-OnError -Message "Failed to add user '$sam': $($_.Exception.Message)"
                continue
            }

            try {
                Invoke-Apply-UserOptions -Identity $sam -Server $DomainCtx.Server -LogonScript $rowLogonScript -ChangePasswordAtNextLogon $mustChange -PasswordNeverExpires $neverExpires
                Write-Host "Created user '$sam' ($display)." -ForegroundColor Green
            }
            catch {
                Invoke-Pause-OnError -Message "User '$sam' was created, but applying account options failed: $($_.Exception.Message)"
            }
        }
    }
    else {
        $logonScript = Get-LogonScriptChoice
        $countInput = Read-Host 'Enter number of users to generate (e.g. 1, 10, 50)'
        [int]$count = 0
        if (-not [int]::TryParse($countInput, [ref]$count) -or $count -lt 1) {
            Invoke-Pause-OnError -Message "Count must be a whole number of at least 1."
            return
        }

        $prefix = (Read-Host "Enter username prefix [default: $ouName]").Trim()
        if ([string]::IsNullOrWhiteSpace($prefix)) { $prefix = $ouName }

        $securePwd = Read-Host "Enter default password for generated users" -AsSecureString

        for ($i = 1; $i -le $count; $i++) {
            $uid = $i.ToString("D3")
            $sam = "$prefix$uid"
            $display = "$ouName $i"

            if (Get-ADUser -Identity $sam -Server $DomainCtx.Server -ErrorAction SilentlyContinue) {
                Write-Warning "User '$sam' already exists. Skipping."
                continue
            }

            try {
                New-UserAccount -Username $sam -DisplayName $display -Password $securePwd -TargetOuDN $ouObj.DistinguishedName -DomainCtx $DomainCtx
            }
            catch {
                Invoke-Pause-OnError -Message "[$i/$count] Failed to add user '$sam': $($_.Exception.Message)"
                continue
            }

            try {
                Invoke-Apply-UserOptions -Identity $sam -Server $DomainCtx.Server -LogonScript $logonScript -ChangePasswordAtNextLogon $mustChange -PasswordNeverExpires $neverExpires
                Write-Host "[$i/$count] Created user '$sam' ($display)." -ForegroundColor Green
            }
            catch {
                Invoke-Pause-OnError -Message "User '$sam' was created, but applying account options failed: $($_.Exception.Message)"
            }
        }
    }
}

function Invoke-ListUsersWorkflow {
    param([Parameter(Mandatory)] $DomainCtx)

    Write-Host "`n--- List Existing AD Users ---" -ForegroundColor Cyan
    Write-Host "1. List users in a specific OU"
    Write-Host "2. Search users across the entire domain (by name/username)"
    $mode = Read-Host "Choose option [1/2]"

    $props = @('DisplayName', 'UserPrincipalName', 'Enabled', 'ScriptPath', 'PasswordNeverExpires', 'CanonicalName')
    $users = @()

    if ($mode -eq '1') {
        $ouName = (Read-Host "Enter OU name or distinguished name (leave blank for entire domain)").Trim()
        if ([string]::IsNullOrWhiteSpace($ouName)) {
            $users = Get-ADUser -Filter * -Server $DomainCtx.Server -Properties $props | Sort-Object SamAccountName
        }
        else {
            try {
                $ouObj = Get-TargetOUByName -OuName $ouName -DomainDN $DomainCtx.DistinguishedName -Server $DomainCtx.Server
            }
            catch {
                Invoke-Pause-OnError -Message $_.Exception.Message
                return
            }
            if (-not $ouObj) {
                Invoke-Pause-OnError -Message "OU '$ouName' not found."
                return
            }
            $users = Get-ADUser -Filter * -SearchBase $ouObj.DistinguishedName -Server $DomainCtx.Server -Properties $props | Sort-Object SamAccountName
        }
    }
    elseif ($mode -eq '2') {
        $term = (Read-Host "Enter search text (SamAccountName, GivenName, Surname, or DisplayName)").Trim()
        if ([string]::IsNullOrWhiteSpace($term)) {
            Invoke-Pause-OnError -Message "Search text cannot be empty."
            return
        }
        $escapedTerm = $term.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29').Replace([string][char]0, '\00')
        $ldapFilter = "(|(sAMAccountName=*$escapedTerm*)(displayName=*$escapedTerm*)(givenName=*$escapedTerm*)(sn=*$escapedTerm*))"
        $users = Get-ADUser -LDAPFilter $ldapFilter -Server $DomainCtx.Server -Properties $props | Sort-Object SamAccountName
    }
    else {
        Invoke-Pause-OnError -Message "Invalid selection."
        return
    }

    if (-not $users -or @($users).Count -eq 0) {
        Write-Host "No matching users found." -ForegroundColor Yellow
        return
    }

    $formatted = $users | Select-Object @{ Name = 'Username'; Expression = { $_.SamAccountName } }, DisplayName,
        @{ Name = 'OU'; Expression = {
            $pathSegments = ([string]$_.CanonicalName -split '/')
            if ($pathSegments.Count -gt 2) {
                $pathSegments[1..($pathSegments.Count - 2)] -join '/'
            }
            else {
                ''
            }
        } },
        @{ Name = 'LogonScript'; Expression = { $_.ScriptPath } },
        Enabled, PasswordNeverExpires, UserPrincipalName
    $formatted | Format-Table -AutoSize

    $exportCsv = Read-Host "Export this list to a CSV file? [y/N]"
    if ($exportCsv -match '^(Y|Yes)$') {
        $outFile = (Read-Host "Enter output CSV path (e.g. C:\Temp\ad_users.csv)").Trim('"').Trim()
        try {
            $exportRows = $formatted | Select-Object Username,
                @{ Name = 'Password'; Expression = { '' } },
                LogonScript, OU, DisplayName, Enabled, PasswordNeverExpires, UserPrincipalName
            $exportRows | Export-Csv -LiteralPath $outFile -NoTypeInformation -Encoding UTF8
            Write-Host "Exported $(@($formatted).Count) user(s) to '$outFile'." -ForegroundColor Green
        }
        catch {
            Invoke-Pause-OnError -Message "Failed to export CSV to '$outFile': $($_.Exception.Message)"
        }
    }
}

function Invoke-EditUsersFromCsvWorkflow {
    param([Parameter(Mandatory)] $DomainCtx)

    Write-Host "`n--- Edit Users from CSV ---" -ForegroundColor Cyan
    Write-Host "Username identifies the existing account; leave Password, LogonScript, or OU blank to keep that setting. Use CLEAR to remove a logon script."
    $csvPath = (Read-Host "Enter full CSV path (columns: Username, Password, LogonScript, OU)").Trim('"').Trim()
    if ([string]::IsNullOrWhiteSpace($csvPath)) {
        Invoke-Pause-OnError -Message "CSV path cannot be empty."
        return
    }
    try {
        $rows = @(Import-UserCsvRows -Path $csvPath)
    }
    catch {
        Invoke-Pause-OnError -Message "Failed to read CSV file '$csvPath': $($_.Exception.Message)"
        return
    }
    $ouCache = @{}
    foreach ($row in $rows) {
        $username = ([string]$row.Username).Trim()
        if ([string]::IsNullOrWhiteSpace($username)) {
            Write-Warning "Skipping a CSV row with an empty Username."
            continue
        }

        try {
            $user = Get-ADUser -Identity $username -Server $DomainCtx.Server -Properties ScriptPath -ErrorAction Stop
        }
        catch {
            Write-Warning "Skipping '$username' because the account could not be found or read: $($_.Exception.Message)"
            continue
        }

        $newPassword = [string]$row.Password
        $newLogonScript = ([string]$row.LogonScript).Trim()
        $targetOuName = ([string]$row.OU).Trim()
        $changePassword = -not [string]::IsNullOrWhiteSpace($newPassword)
        $changeLogonScript = -not [string]::IsNullOrWhiteSpace($newLogonScript)
        $changeOu = -not [string]::IsNullOrWhiteSpace($targetOuName)

        if (-not ($changePassword -or $changeLogonScript -or $changeOu)) {
            Write-Warning "Skipping '$username' because the row contains no changes."
            continue
        }
        if ($changeLogonScript -and -not (Test-LogonScriptName -ScriptName $newLogonScript -AllowClear)) {
            Write-Warning "Skipping '$username' because logon script '$newLogonScript' must end with .bat or .cmd, or be CLEAR."
            continue
        }

        $targetOu = $null
        if ($changeOu) {
            try {
                $targetOu = Get-CachedTargetOU -OuName $targetOuName -DomainCtx $DomainCtx -Cache $ouCache
            }
            catch {
                Write-Warning "Skipping '$username' because OU '$targetOuName' could not be resolved: $($_.Exception.Message)"
                continue
            }
        }

        try {
            if ($changeOu) {
                Move-ADObject -Identity $user.DistinguishedName -TargetPath $targetOu.DistinguishedName -Server $DomainCtx.Server
            }
            $userAttributes = @{}
            if ($changeLogonScript) {
                if ($newLogonScript -ieq 'CLEAR') {
                    $userAttributes['Clear'] = @('scriptPath')
                }
                else {
                    $userAttributes['ScriptPath'] = $newLogonScript
                }
            }
            Set-UserAccountChanges -Identity $username -Server $DomainCtx.Server -Attributes $userAttributes -Password $newPassword
            Write-Host "Updated user '$username'." -ForegroundColor Green
        }
        catch {
            Write-Warning "Failed to fully update '$username'; earlier changes in this row may already have been applied: $($_.Exception.Message)"
        }
    }
}

function Invoke-EditUserWorkflow {
    param([Parameter(Mandatory)] $DomainCtx)

    Write-Host "`n--- Edit Existing AD User ---" -ForegroundColor Cyan
    $sam = (Read-Host "Enter the SamAccountName (username) of the user to edit").Trim()
    if ([string]::IsNullOrWhiteSpace($sam)) {
        Invoke-Pause-OnError -Message "Username cannot be empty."
        return
    }

    $user = Get-ADUser -Identity $sam -Server $DomainCtx.Server -Properties DisplayName, GivenName, Surname, ScriptPath, Enabled, PasswordNeverExpires, UserPrincipalName -ErrorAction SilentlyContinue
    if (-not $user) {
        Invoke-Pause-OnError -Message "User '$sam' was not found in Active Directory."
        return
    }

    Write-Host "`nCurrent settings for '$($user.SamAccountName)':" -ForegroundColor Yellow
    [PSCustomObject]@{
        SamAccountName       = $user.SamAccountName
        DisplayName          = $user.DisplayName
        GivenName            = $user.GivenName
        Surname              = $user.Surname
        Enabled              = $user.Enabled
        ScriptPath           = $user.ScriptPath
        PasswordNeverExpires = $user.PasswordNeverExpires
    } | Format-List

    Write-Host "Leave any prompt blank to keep its current value."
    $newDisplay = Read-Host "New Display Name [current: $($user.DisplayName)]"
    $newGiven   = Read-Host "New First Name [current: $($user.GivenName)]"
    $newSurname = Read-Host "New Last Name [current: $($user.Surname)]"
    $newScript  = Read-Host "New Logon Script (enter 'CLEAR' to remove) [current: $($user.ScriptPath)]"
    $newEnabled = Read-Host "Account status - Enable (E), Disable (D), or Keep [E/D/blank]"
    $newPwdOpt  = Read-Host "Password flag - Force change next logon (C), Never expires (N), or Keep [C/N/blank]"
    $newPwd     = Read-Host "Reset password to new value (leave blank to keep current password)"

    try {
        if (-not (Test-LogonScriptName -ScriptName $newScript -AllowClear)) {
            throw "Logon script must end with .bat or .cmd, be CLEAR, or be left blank."
        }

        $userAttributes = @{}

        if (-not [string]::IsNullOrWhiteSpace($newDisplay)) { $userAttributes['DisplayName'] = $newDisplay.Trim() }
        if (-not [string]::IsNullOrWhiteSpace($newGiven))   { $userAttributes['GivenName']   = $newGiven.Trim() }
        if (-not [string]::IsNullOrWhiteSpace($newSurname)) { $userAttributes['Surname']     = $newSurname.Trim() }

        if ($newScript -eq 'CLEAR') {
            $userAttributes['Clear'] = @('scriptPath')
        }
        elseif (-not [string]::IsNullOrWhiteSpace($newScript)) {
            $userAttributes['ScriptPath'] = $newScript.Trim()
        }

        if ($newEnabled -match '^(E|Enable)$') {
            $userAttributes['Enabled'] = $true
        }
        elseif ($newEnabled -match '^(D|Disable)$') {
            $userAttributes['Enabled'] = $false
        }

        if ($newPwdOpt -match '^(C|Change)$') {
            $userAttributes['PasswordNeverExpires'] = $false
            $userAttributes['ChangePasswordAtLogon'] = $true
        }
        elseif ($newPwdOpt -match '^(N|Never)$') {
            $userAttributes['PasswordNeverExpires'] = $true
            $userAttributes['ChangePasswordAtLogon'] = $false
        }

        Set-UserAccountChanges -Identity $user.SamAccountName -Server $DomainCtx.Server -Attributes $userAttributes -Password $newPwd

        Write-Host "Successfully updated '$($user.SamAccountName)'." -ForegroundColor Green
    }
    catch {
        Invoke-Pause-OnError -Message "Failed to update '$($user.SamAccountName)': $($_.Exception.Message)"
    }
}

# --- Main Loop ---
$domainCtx = Get-TargetDomainContext

while ($true) {
    Write-Host "`n==========================================" -ForegroundColor Cyan
    Write-Host " AD DS User Management ($($domainCtx.DnsRoot))" -ForegroundColor Cyan
    Write-Host "==========================================" -ForegroundColor Cyan
    Write-Host "1. Create Users (Auto-generate or CSV)"
    Write-Host "2. List and Export Existing Users (by OU or Search)"
    Write-Host "3. Edit an Existing User (Interactive)"
    Write-Host "4. Edit Users from CSV"
    Write-Host "5. Export CSV Model / Template"
    Write-Host "6. Switch Target Domain"
    Write-Host "7. Exit"
    $choice = (Read-Host "Select an option [1-7]").Trim()

    switch ($choice) {
        '1' { Invoke-CreateUsersWorkflow -DomainCtx $domainCtx }
        '2' { Invoke-ListUsersWorkflow -DomainCtx $domainCtx }
        '3' { Invoke-EditUserWorkflow -DomainCtx $domainCtx }
        '4' { Invoke-EditUsersFromCsvWorkflow -DomainCtx $domainCtx }
        '5' { Invoke-ExportCsvTemplateWorkflow }
        '6' { $domainCtx = Get-TargetDomainContext }
        '7' { Write-Host "Exiting."; break }
        default { Invoke-Pause-OnError -Message "Please enter a number between 1 and 7." }
    }

    if ($choice -eq '7') { break }
}