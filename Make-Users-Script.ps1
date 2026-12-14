<#
.SYNOPSIS
    Interactive Active Directory user manager for CSV and manual user workflows.
.DESCRIPTION
    Uses the ActiveDirectory module to add or update users from CSV, generate
    usernames automatically, edit one user interactively, list and export
    users, generate a CSV template, and switch the target domain. Menus and
    record selection use numbered terminal prompts. CSV processing finishes
    with a per-row outcome report and status totals.

    Requires Windows PowerShell with the ActiveDirectory module and an elevated
    account authorized to manage the target domain.

    CSV columns: Username is required. Password is required for new accounts
    and optional for existing accounts. LogonScript, OU, FirstName, and
    LastName are optional. LogonScript values must contain .bat or .cmd and may
    include arguments after the script path. The supplied value is written to
    the account's script path without parsing arguments or checking the file.
    Nonblank values update existing accounts; CLEAR removes an existing logon
    script. CSV processing does not rename usernames.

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

function Format-TerminalChoiceLabel {
    param(
        [Parameter(Mandatory)][object]$Item,
        [string[]]$DisplayProperties = @()
    )

    if ($Item -is [string]) {
        return $Item
    }

    $labels = @(
        foreach ($propertyName in $DisplayProperties) {
            $property = $Item.PSObject.Properties[$propertyName]
            if ($null -ne $property) {
                "$propertyName=$($property.Value)"
            }
        }
    )
    if ($labels.Count -gt 0) {
        return ($labels -join ' | ')
    }

    return [string]$Item
}

function Select-TerminalChoice {
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][object[]]$Items,
        [string[]]$DisplayProperties = @()
    )

    if ($Items.Count -eq 0) {
        throw "Cannot select an item because '$Title' has no options."
    }

    Write-Host "`n$Title" -ForegroundColor Cyan
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $label = Format-TerminalChoiceLabel -Item $Items[$i] -DisplayProperties $DisplayProperties
        Write-Host ("{0}. {1}" -f ($i + 1), $label)
    }

    while ($true) {
        $answer = (Read-Host "Enter an option number from 1 to $($Items.Count)").Trim()
        if ([string]::IsNullOrWhiteSpace($answer) -or $answer -eq '0') {
            return $null
        }

        [int]$selection = 0
        if (-not [int]::TryParse($answer, [ref]$selection) -or $selection -lt 1 -or $selection -gt $Items.Count) {
            Write-Warning "Enter a number from 1 to $($Items.Count)"
            continue
        }

        return $Items[$selection - 1]
    }
}

function Select-TerminalItems {
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][object[]]$Items,
        [string[]]$DisplayProperties = @()
    )
    
    if ($Items.Count -eq 0) {
        return @()
    }

    Write-Host "`n$Title" -ForegroundColor Cyan
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $label = Format-TerminalChoiceLabel -Item $Items[$i] -DisplayProperties $DisplayProperties
        Write-Host ("{0}. {1}" -f ($i + 1), $label)
    }

    while ($true) {
        $answer = (Read-Host 'Enter one or more numbers separated by commas (0 or Enter to cancel)').Trim()
        if ([string]::IsNullOrWhiteSpace($answer) -or $answer -eq '0') {
            return @()
        }

        $selectionNumbers = New-Object 'System.Collections.Generic.List[int]'
        $validSelection = $true
        foreach ($part in ($answer -split ',')) {
            [int]$selection = 0
            $value = $part.Trim()
            if (-not [int]::TryParse($value, [ref]$selection) -or $selection -lt 1 -or $selection -gt $Items.Count) {
                Write-Warning "Enter numbers from 1 to $($Items.Count), separated by commas, or 0 to cancel."
                $validSelection = $false
                break
            }
            if (-not $selectionNumbers.Contains($selection)) {
                $selectionNumbers.Add($selection)
            }
        }

        if ($validSelection) {
            return @($selectionNumbers | ForEach-Object { $Items[$_ - 1] })
        }
    }
}

function Read-ValidatedYesNo {
    param([Parameter(Mandatory)][string]$Prompt)

    Clear-Host
    while ($true) {
        $answer = (Read-Host "$Prompt [Y/N]").Trim()
        if ($answer -match '^(Y|YES)$') {
            return $true
        }
        if ($answer -match '^(N|NO)$') {
            return $false
        }

        Write-Warning 'Enter Y/Yes or N/No.'
    }
}

# Detect a domain when possible; a negative confirmation requests manual entry.
function Get-TargetDomainContext {
    param([object]$CurrentContext)

    $detectedContext = $null
    try {
        $dom = Get-ADDomain -Current LocalComputer
        Write-Host "Detected AD Domain: $($dom.DNSRoot) ($($dom.DistinguishedName))" -ForegroundColor Cyan
        $detectedContext = [PSCustomObject]@{
            DnsRoot           = $dom.DNSRoot
            DistinguishedName = $dom.DistinguishedName
            Server            = $dom.DNSRoot
        }
    }
    catch {
        $detectedContext = $null
    }

    if ($detectedContext) {
        $useDetectedDomain = Read-ValidatedYesNo -Prompt "Use detected domain '$($detectedContext.DnsRoot)'"
        if ($useDetectedDomain) {
            return $detectedContext
        }
    }
    elseif ($CurrentContext) {
        Write-Warning "The local domain could not be detected. Entering a new target domain."
    }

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

function Get-TargetOUOptions {
    param([Parameter(Mandatory)]$DomainCtx)

    $ous = @(Get-ADOrganizationalUnit -Filter * -SearchBase $DomainCtx.DistinguishedName -Server $DomainCtx.Server -Properties CanonicalName | Sort-Object CanonicalName)
    foreach ($ou in $ous) {
        $canonicalParts = ([string]$ou.CanonicalName -split '/')
        $relativePath = if ($canonicalParts.Count -gt 1) {
            $canonicalParts[1..($canonicalParts.Count - 1)] -join '/'
        }
        else {
            ''
        }

        [PSCustomObject]@{
            Name              = $ou.Name
            Path              = $relativePath
            DistinguishedName = $ou.DistinguishedName
        }
    }
}

function Select-TargetOU {
    param(
        [Parameter(Mandatory)]$DomainCtx,
        [switch]$AllowCreate
    )

    $options = @(Get-TargetOUOptions -DomainCtx $DomainCtx)
    if ($AllowCreate) {
        $options += [PSCustomObject]@{
            Name              = '[Create a new OU]'
            Path              = ''
            DistinguishedName = ''
        }
    }

    $selection = Select-TerminalChoice -Title 'Select a target OU' -Items $options -DisplayProperties @('Name', 'Path')
    if ($null -eq $selection) {
        return $null
    }
    if ([string]::IsNullOrWhiteSpace($selection.DistinguishedName)) {
        $ouName = (Read-Host 'Enter the new OU name').Trim()
        if ([string]::IsNullOrWhiteSpace($ouName)) {
            return $null
        }
        return Invoke-Ensure-TargetOU -OuName $ouName -DomainDN $DomainCtx.DistinguishedName -Server $DomainCtx.Server
    }

    return $selection
}

function ConvertTo-LdapFilterValue {
    param([Parameter(Mandatory)][string]$Value)

    return $Value.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29').Replace([string][char]0, '\00')
}

function Search-TargetUsers {
    param(
        [Parameter(Mandatory)]$DomainCtx,
        [Parameter(Mandatory)][string]$Term,
        [string[]]$Properties = @('DisplayName', 'GivenName', 'Surname', 'ScriptPath', 'Enabled', 'PasswordNeverExpires', 'UserPrincipalName', 'CanonicalName')
    )

    $escapedTerm = ConvertTo-LdapFilterValue -Value $Term
    $ldapFilter = "(|(sAMAccountName=*$escapedTerm*)(displayName=*$escapedTerm*)(givenName=*$escapedTerm*)(sn=*$escapedTerm*))"
    return @(Get-ADUser -LDAPFilter $ldapFilter -Server $DomainCtx.Server -Properties $Properties | Sort-Object SamAccountName)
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

    # This substring check allows arguments after the extension; it does not
    # verify the file path or parse the arguments.
    return $ScriptName -match '\.(bat|cmd)'
}

function Get-LogonScriptChoice {
    $openNetlogon = Select-TerminalChoice -Title "Open \\$env:COMPUTERNAME\netlogon?" -Items @('Yes', 'No')
    if ($openNetlogon -eq 'Yes') {
        $netlogonPath = "\\$env:COMPUTERNAME\netlogon"
        if (Test-Path $netlogonPath) {
            Start-Process explorer.exe $netlogonPath
        }
        else {
            Invoke-Pause-OnError -Message "Path '$netlogonPath' is not accessible on this machine."
        }
    }

    while ($true) {
        $scriptName = (Read-Host 'Enter logon script path (.bat/.cmd, optionally followed by arguments; leave blank to skip)').Trim()
        if ([string]::IsNullOrWhiteSpace($scriptName)) {
            return $null
        }
        if (Test-LogonScriptName -ScriptName $scriptName) {
            return $scriptName
        }
        Invoke-Pause-OnError -Message "Logon script path must include .bat or .cmd (or be left blank)."
    }
}

function Set-UserAccountChanges {
    param(
        [Parameter(Mandatory)][string]$Identity,
        [Parameter(Mandatory)][string]$Server,
        [hashtable]$Attributes = @{},
        [string]$PlainPWD
    )

    if ($Attributes.Count -gt 0) {
        $setParams = @{ Identity = $Identity; Server = $Server }
        foreach ($attribute in $Attributes.Keys) {
            $setParams[$attribute] = $Attributes[$attribute]
        }
        Set-ADUser @setParams
    }

    if (-not [string]::IsNullOrWhiteSpace($PlainPWD)) {
        $securePassword = ConvertTo-SecureString $PlainPWD -AsPlainText -Force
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

function Add-CsvWorkflowReportEntry {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Report,
        [Parameter(Mandatory)][int]$Row,
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][string]$Status,
        [Parameter(Mandatory)][string]$Details
    )

    [void]$Report.Add([PSCustomObject]@{
        Row      = $Row
        Username = $Username
        Status   = $Status
        Details  = $Details
    })
}

function Show-CsvWorkflowReport {
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Report
    )

    Write-Host "`n--- $Title ---" -ForegroundColor Cyan
    if ($Report.Count -eq 0) {
        Write-Host 'No CSV rows were processed.' -ForegroundColor Yellow
    }
    else {
        $Report | Format-Table Row, Username, Status, Details -AutoSize -Wrap | Out-Host
        $summary = foreach ($status in @('Created', 'Updated', 'Partial', 'Failed', 'Skipped')) {
            $count = @($Report | Where-Object { $_.Status -eq $status }).Count
            "{0}: {1}" -f $status, $count
        }
        Write-Host "Processed $($Report.Count) row(s) - $($summary -join ', ')." -ForegroundColor Cyan
    }

    Read-Host 'Press Enter to return to the menu' | Out-Null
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

        $openFile = Select-TerminalChoice -Title 'Open the CSV template now?' -Items @('Yes', 'No')
        if ($openFile -eq 'Yes') {
            Start-Process -FilePath $outPath
        }
    }
    catch {
        Invoke-Pause-OnError -Message "Failed to create CSV model: $($_.Exception.Message)"
    }
}

function Invoke-CreateUsersWorkflow {
    param(
        [Parameter(Mandatory)] $DomainCtx,
        [Parameter(Mandatory)][ValidateSet('Csv', 'Generate')][string]$CreationMode
    )

    try {
        $ouObj = Select-TargetOU -DomainCtx $DomainCtx -AllowCreate
    }
    catch {
        Invoke-Pause-OnError -Message "Failed to select or create the target OU: $($_.Exception.Message)"
        return
    }
    if ($null -eq $ouObj) {
        return
    }
    $ouName = $ouObj.Name

    $mustChangeChoice = Select-TerminalChoice -Title 'Require password change at next logon?' -Items @('Yes', 'No')
    if ($null -eq $mustChangeChoice) {
        return
    }
    $mustChange = $mustChangeChoice -eq 'Yes'
    $neverExpires    = $false

    if ($CreationMode -eq 'Csv') {
        Invoke-CreateOrUpdateUsersFromCsvWorkflow -DomainCtx $DomainCtx -DefaultOU $ouObj -ChangePasswordAtNextLogon $mustChange
        return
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

function Invoke-CreateOrUpdateUsersFromCsvWorkflow {
    param(
        [Parameter(Mandatory)] $DomainCtx,
        [Parameter(Mandatory)] $DefaultOU,
        [Parameter(Mandatory)][bool]$ChangePasswordAtNextLogon
    )

    $csvPath = (Read-Host 'Enter full CSV path (columns: Username, Password, LogonScript, OU, FirstName, LastName)').Trim('"').Trim()
    if ([string]::IsNullOrWhiteSpace($csvPath)) {
        Invoke-Pause-OnError -Message 'CSV path cannot be empty.'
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
    $ouCache[$DefaultOU.Name] = $DefaultOU
    $report = New-Object 'System.Collections.Generic.List[object]'
    $rowNumber = 0

    foreach ($row in $rows) {
        $rowNumber++
        $username = ([string]$row.Username).Trim()
        $reportUsername = if ([string]::IsNullOrWhiteSpace($username)) { '(blank)' } else { $username }
        if ([string]::IsNullOrWhiteSpace($username)) {
            Add-CsvWorkflowReportEntry -Report $report -Row $rowNumber -Username $reportUsername -Status 'Skipped' -Details 'Username is blank.'
            Write-Warning "Skipping CSV row ${rowNumber}: Username is blank."
            continue
        }

        $identityFilter = "(sAMAccountName=$(ConvertTo-LdapFilterValue -Value $username))"
        try {
            $matchingUsers = @(Get-ADUser -LDAPFilter $identityFilter -Server $DomainCtx.Server -ErrorAction Stop)
        }
        catch {
            $details = "Account lookup failed: $($_.Exception.Message)"
            Add-CsvWorkflowReportEntry -Report $report -Row $rowNumber -Username $username -Status 'Failed' -Details $details
            Write-Warning "Failed to determine whether '$username' exists: $($_.Exception.Message)"
            continue
        }

        $existingUser = if ($matchingUsers.Count -gt 0) { $matchingUsers[0] } else { $null }
        $password = [string]$row.Password
        $firstName = ([string]$row.FirstName).Trim()
        $lastName = ([string]$row.LastName).Trim()
        $logonScript = ([string]$row.LogonScript).Trim()
        $ouName = ([string]$row.OU).Trim()

        if ($existingUser) {
            $changePassword = -not [string]::IsNullOrWhiteSpace($password)
            $changeFirstName = -not [string]::IsNullOrWhiteSpace($firstName)
            $changeLastName = -not [string]::IsNullOrWhiteSpace($lastName)
            $changeLogonScript = -not [string]::IsNullOrWhiteSpace($logonScript)
            $changeOu = -not [string]::IsNullOrWhiteSpace($ouName)

            if (-not ($changePassword -or $changeFirstName -or $changeLastName -or $changeLogonScript -or $changeOu)) {
                Add-CsvWorkflowReportEntry -Report $report -Row $rowNumber -Username $username -Status 'Skipped' -Details 'Existing account row contains no changes.'
                Write-Warning "Skipping '$username' because the row contains no changes."
                continue
            }
            if ($changeLogonScript -and -not (Test-LogonScriptName -ScriptName $logonScript -AllowClear)) {
                $details = "Logon script '$logonScript' must include .bat or .cmd, or be CLEAR."
                Add-CsvWorkflowReportEntry -Report $report -Row $rowNumber -Username $username -Status 'Skipped' -Details $details
                Write-Warning "Skipping '$username': $details"
                continue
            }

            $targetOU = $null
            if ($changeOu) {
                try {
                    $targetOU = Get-CachedTargetOU -OuName $ouName -DomainCtx $DomainCtx -Cache $ouCache
                }
                catch {
                    $details = "OU '$ouName' could not be resolved: $($_.Exception.Message)"
                    Add-CsvWorkflowReportEntry -Report $report -Row $rowNumber -Username $username -Status 'Skipped' -Details $details
                    Write-Warning "Skipping '$username': $details"
                    continue
                }
            }

            try {
                if ($changeOu) {
                    Move-ADObject -Identity $existingUser.DistinguishedName -TargetPath $targetOU.DistinguishedName -Server $DomainCtx.Server
                }

                $userAttributes = @{}
                if ($changeFirstName) { $userAttributes['GivenName'] = $firstName }
                if ($changeLastName) { $userAttributes['Surname'] = $lastName }
                if ($changeLogonScript) {
                    if ($logonScript -ieq 'CLEAR') {
                        $userAttributes['Clear'] = @('scriptPath')
                    }
                    else {
                        $userAttributes['ScriptPath'] = $logonScript
                    }
                }
                Set-UserAccountChanges -Identity $username -Server $DomainCtx.Server -Attributes $userAttributes -Password $password

                $updatedFields = @()
                if ($changePassword) { $updatedFields += 'password reset' }
                if ($changeFirstName) { $updatedFields += 'first name updated' }
                if ($changeLastName) { $updatedFields += 'last name updated' }
                if ($changeLogonScript) {
                    $scriptUpdate = if ($logonScript -ieq 'CLEAR') { 'logon script cleared' } else { 'logon script updated' }
                    $updatedFields += $scriptUpdate
                }
                if ($changeOu) { $updatedFields += "moved to OU '$ouName'" }

                Add-CsvWorkflowReportEntry -Report $report -Row $rowNumber -Username $username -Status 'Updated' -Details "Updated: $($updatedFields -join ', ')."
                Write-Host "Updated user '$username'." -ForegroundColor Green
            }
            catch {
                $failureMessage = $_.Exception.Message
                Add-CsvWorkflowReportEntry -Report $report -Row $rowNumber -Username $username -Status 'Partial' -Details "Update failed; earlier changes may already have been applied: $failureMessage"
                Write-Warning "Failed to fully update '$username'; earlier changes in this row may already have been applied: $failureMessage"
            }
            continue
        }

        if ([string]::IsNullOrWhiteSpace($password)) {
            Add-CsvWorkflowReportEntry -Report $report -Row $rowNumber -Username $username -Status 'Skipped' -Details 'Password is required for a new account.'
            Write-Warning "Skipping new user '$username' because Password is blank."
            continue
        }
        if (-not (Test-LogonScriptName -ScriptName $logonScript)) {
            $details = "Logon script '$logonScript' must include .bat or .cmd for a new account."
            Add-CsvWorkflowReportEntry -Report $report -Row $rowNumber -Username $username -Status 'Skipped' -Details $details
            Write-Warning "Skipping new user '$username': $details"
            continue
        }

        $targetOUName = if ([string]::IsNullOrWhiteSpace($ouName)) { $DefaultOU.Name } else { $ouName }
        try {
            $targetOU = Get-CachedTargetOU -OuName $targetOUName -DomainCtx $DomainCtx -Cache $ouCache
        }
        catch {
            $details = "OU '$targetOUName' could not be resolved: $($_.Exception.Message)"
            Add-CsvWorkflowReportEntry -Report $report -Row $rowNumber -Username $username -Status 'Skipped' -Details $details
            Write-Warning "Skipping new user '$username': $details"
            continue
        }

        $displayName = "$firstName $lastName".Trim()
        if ([string]::IsNullOrWhiteSpace($displayName)) {
            $displayName = $username
        }
        try {
            $securePassword = ConvertTo-SecureString $password -AsPlainText -Force
            New-UserAccount -Username $username -DisplayName $displayName -FirstName $firstName -LastName $lastName -Password $securePassword -TargetOuDN $targetOU.DistinguishedName -DomainCtx $DomainCtx
        }
        catch {
            $failureMessage = $_.Exception.Message
            Add-CsvWorkflowReportEntry -Report $report -Row $rowNumber -Username $username -Status 'Failed' -Details "Account creation failed: $failureMessage"
            Write-Warning "Failed to add user '$username': $failureMessage"
            continue
        }

        try {
            Invoke-Apply-UserOptions -Identity $username -Server $DomainCtx.Server -LogonScript $logonScript -ChangePasswordAtNextLogon $ChangePasswordAtNextLogon -PasswordNeverExpires $false
            Add-CsvWorkflowReportEntry -Report $report -Row $rowNumber -Username $username -Status 'Created' -Details 'Account created and options applied.'
            Write-Host "Created user '$username' ($displayName)." -ForegroundColor Green
        }
        catch {
            $failureMessage = $_.Exception.Message
            Add-CsvWorkflowReportEntry -Report $report -Row $rowNumber -Username $username -Status 'Partial' -Details "Account created, but applying account options failed: $failureMessage"
            Write-Warning "User '$username' was created, but applying account options failed: $failureMessage"
        }
    }

    Show-CsvWorkflowReport -Title 'Add or Update Users from CSV Report' -Report $report.ToArray()
}

function Invoke-ListUsersWorkflow {
    param([Parameter(Mandatory)] $DomainCtx)

    Write-Host "`n--- List Existing AD Users ---" -ForegroundColor Cyan
    $mode = Select-TerminalChoice -Title 'Choose how to find users' -Items @(
        'Browse users in an OU or the entire domain'
        'Search users across the domain'
    )
    if ($null -eq $mode) {
        return
    }

    $props = @('DisplayName', 'UserPrincipalName', 'Enabled', 'ScriptPath', 'PasswordNeverExpires', 'CanonicalName')
    $users = @()

    if ($mode -eq 'Browse users in an OU or the entire domain') {
        $ouOptions = @(
            [PSCustomObject]@{
                Name              = 'Entire domain'
                Path              = '(all organizational units)'
                DistinguishedName = $DomainCtx.DistinguishedName
            }
        ) + @(Get-TargetOUOptions -DomainCtx $DomainCtx)
        $ouChoice = Select-TerminalChoice -Title 'Select an OU to browse' -Items $ouOptions -DisplayProperties @('Name', 'Path')
        if ($null -eq $ouChoice) {
            return
        }

        if ($ouChoice.DistinguishedName -eq $DomainCtx.DistinguishedName) {
            $users = Get-ADUser -Filter * -Server $DomainCtx.Server -Properties $props | Sort-Object SamAccountName
        }
        else {
            $users = Get-ADUser -Filter * -SearchBase $ouChoice.DistinguishedName -Server $DomainCtx.Server -Properties $props | Sort-Object SamAccountName
        }
    }
    else {
        $term = (Read-Host "Enter search text (SamAccountName, GivenName, Surname, or DisplayName)").Trim()
        if ([string]::IsNullOrWhiteSpace($term)) {
            Invoke-Pause-OnError -Message "Search text cannot be empty."
            return
        }
        $users = Search-TargetUsers -DomainCtx $DomainCtx -Term $term -Properties $props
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
    $selectedUsers = @(Select-TerminalItems -Title 'Users found (select one or more rows to export)' -Items @($formatted) -DisplayProperties @('Username', 'DisplayName', 'OU', 'Enabled'))
    if ($selectedUsers.Count -eq 0) {
        return
    }

    $exportCsv = Select-TerminalChoice -Title 'Export the selected users to CSV?' -Items @('Yes', 'No')
    if ($exportCsv -eq 'Yes') {
        $outFile = (Read-Host "Enter output CSV path (e.g. C:\Temp\ad_users.csv)").Trim('"').Trim()
        if ([string]::IsNullOrWhiteSpace($outFile)) {
            Invoke-Pause-OnError -Message "Output CSV path cannot be empty."
            return
        }
        try {
            $exportRows = $selectedUsers | Select-Object Username,
                @{ Name = 'Password'; Expression = { '' } },
                LogonScript, OU, DisplayName, Enabled, PasswordNeverExpires, UserPrincipalName
            $exportRows | Export-Csv -LiteralPath $outFile -NoTypeInformation -Encoding UTF8
            Write-Host "Exported $($selectedUsers.Count) user(s) to '$outFile'." -ForegroundColor Green
        }
        catch {
            Invoke-Pause-OnError -Message "Failed to export CSV to '$outFile': $($_.Exception.Message)"
        }
    }
}

function Invoke-EditUserWorkflow {
    param([Parameter(Mandatory)] $DomainCtx)

    Write-Host "`n--- Edit Existing AD User ---" -ForegroundColor Cyan
    $term = (Read-Host "Enter search text to find the user (SamAccountName, GivenName, Surname, or DisplayName)").Trim()
    if ([string]::IsNullOrWhiteSpace($term)) {
        Invoke-Pause-OnError -Message "Search text cannot be empty."
        return
    }

    $users = @(Search-TargetUsers -DomainCtx $DomainCtx -Term $term -Properties @('DisplayName', 'GivenName', 'Surname', 'ScriptPath', 'Enabled', 'PasswordNeverExpires', 'UserPrincipalName'))
    if ($users.Count -eq 0) {
        Write-Host "No matching users found." -ForegroundColor Yellow
        return
    }

    $user = Select-TerminalChoice -Title 'Select the user to edit' -Items $users -DisplayProperties @('SamAccountName', 'DisplayName', 'Enabled', 'ScriptPath')
    if ($null -eq $user) {
        return
    }

    Write-Host "`nCurrent settings for '$($user.SamAccountName)':" -ForegroundColor Yellow
    $currentSettings = [PSCustomObject]@{
        SamAccountName       = $user.SamAccountName
        DisplayName          = $user.DisplayName
        GivenName            = $user.GivenName
        Surname              = $user.Surname
        Enabled              = $user.Enabled
        ScriptPath           = $user.ScriptPath
        PasswordNeverExpires = $user.PasswordNeverExpires
    }
    $currentSettings | Format-List | Out-Host

    Write-Host "Leave any prompt blank to keep its current value."
    $newDisplay = Read-Host "New Display Name [current: $($user.DisplayName)]"
    $newGiven   = Read-Host "New First Name [current: $($user.GivenName)]"
    $newSurname = Read-Host "New Last Name [current: $($user.Surname)]"
    $newScript  = Read-Host "New Logon Script path (arguments allowed; enter 'CLEAR' to remove) [current: $($user.ScriptPath)]"
    $newEnabled = Select-TerminalChoice -Title 'Choose account status' -Items @(
        'Keep current status'
        'Enable account'
        'Disable account'
    )
    if ($null -eq $newEnabled) {
        return
    }
    $newPwdOpt = Select-TerminalChoice -Title 'Choose password settings' -Items @(
        'Keep current password settings'
        'Require password change at next logon'
        'Password never expires'
    )
    if ($null -eq $newPwdOpt) {
        return
    }
    $newPwd     = Read-Host "Reset password to new value (leave blank to keep current password)"

    try {
        if (-not (Test-LogonScriptName -ScriptName $newScript -AllowClear)) {
            throw "Logon script path must include .bat or .cmd, be CLEAR, or be left blank."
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

        if ($newEnabled -eq 'Enable account') {
            $userAttributes['Enabled'] = $true
        }
        elseif ($newEnabled -eq 'Disable account') {
            $userAttributes['Enabled'] = $false
        }

        if ($newPwdOpt -eq 'Require password change at next logon') {
            $userAttributes['PasswordNeverExpires'] = $false
            $userAttributes['ChangePasswordAtLogon'] = $true
        }
        elseif ($newPwdOpt -eq 'Password never expires') {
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

function Invoke-ManageUsersWorkflow {
    param([Parameter(Mandatory)] $DomainCtx)

    $action = Select-TerminalChoice -Title 'Manage users' -Items @(
        'Add or update users from CSV'
        'Add users automatically'
        'Edit one user'
        'Back to main menu'
    )

    if ($null -eq $action) {
        return
    }

    switch ($action) {
        'Add or update users from CSV' { Invoke-CreateUsersWorkflow -DomainCtx $DomainCtx -CreationMode Csv }
        'Add users automatically' { Invoke-CreateUsersWorkflow -DomainCtx $DomainCtx -CreationMode Generate }
        'Edit one user'         { Invoke-EditUserWorkflow -DomainCtx $DomainCtx }
    }
}

# --- Main Loop ---
$domainCtx = Get-TargetDomainContext

while ($true) {
    Clear-Host
    Write-Host "`n==========================================" -ForegroundColor Cyan
    Write-Host " AD DS User Management ($($domainCtx.DnsRoot))" -ForegroundColor Cyan
    Write-Host "==========================================" -ForegroundColor Cyan
    $choice = Select-TerminalChoice -Title "AD DS User Management ($($domainCtx.DnsRoot))" -Items @(
        'Manage Users (Add / Edit)'
        'List and Export Existing Users'
        'Export CSV Model / Template'
        'Switch Target Domain'
        'Exit'
    )

    if ($choice -eq 'Exit') {
        Write-Host "Exiting."
        break
    }

    switch ($choice) {
        'Manage Users (Add / Edit)' { Invoke-ManageUsersWorkflow -DomainCtx $domainCtx }
        'List and Export Existing Users' { Invoke-ListUsersWorkflow -DomainCtx $domainCtx }
        'Export CSV Model / Template' { Invoke-ExportCsvTemplateWorkflow }
        'Switch Target Domain' {
            $newDomainCtx = Get-TargetDomainContext -CurrentContext $domainCtx
            if ($newDomainCtx) {
                $domainCtx = $newDomainCtx
            }
        }
    }
}