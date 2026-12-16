<#
.SYNOPSIS
    Lipa ICT Windows 10/11 provisioning, audit en Autotask-handover.
.DESCRIPTION
    Werkt met Windows PowerShell 5.1 en PowerShell 7+, lokaal en via irm | iex.
    De audit-only module voert geen configuratiewijzigingen of installaties uit.
#>
[CmdletBinding()]
param(
    [string]$CustomerName,
    [string]$CustomerAbbreviation,
    [string]$TicketNumber,
    [string]$ComputerName,
    [Alias('Modules')]
    [string[]]$SoftwareModules,
    [switch]$SkipIntake,
    [switch]$SkipBaseline,
    [switch]$SkipWindowsUpdates,
    [switch]$SkipVendorUpdateScans,
    [string]$ConfigPath,
    [switch]$UserPhase
)

$ErrorActionPreference = 'Stop'
$script:OriginalScriptText = if (-not $PSCommandPath) {
    $MyInvocation.MyCommand.Definition
}
else {
    $null
}
$script:StartupParameters = @{}
foreach ($parameterName in $PSBoundParameters.Keys) {
    $parameterValue = $PSBoundParameters[$parameterName]
    if ($parameterValue -is [switch]) {
        $parameterValue = [bool]$parameterValue
    }
    $script:StartupParameters[$parameterName] = $parameterValue
}
$script:ModulesWereProvided = $PSBoundParameters.ContainsKey('SoftwareModules')
$script:RequestedModules = $SoftwareModules
$script:Actions = New-Object 'System.Collections.Generic.List[object]'
$script:Warnings = New-Object 'System.Collections.Generic.List[string]'
$script:Credentials = New-Object 'System.Collections.Generic.List[object]'
$script:SelectedModules = @()
$script:CustomerName = $CustomerName
$script:CustomerAbbreviation = $CustomerAbbreviation
$script:TicketNumber = $TicketNumber
$script:ComputerName = $ComputerName
$script:EndUser = $null
$script:EndUserIsAdmin = $false
$script:IsAuditOnly = $false
$script:NeedReboot = $false
$script:UpdateNote = ''
$script:Config = $null
$script:ConfigPath = $ConfigPath
$script:FormFactor = 'Onbekend'
$script:Edition = 'Onbekend'
$script:HelpdeskUrl = 'https://www.lipa.be' # Pas aan als Lipa een ander helpdeskadres gebruikt.
$script:OutputFile = 'C:\Temp\Lipa-Ticket-Output.txt'

function Write-Status {
    param([string]$Message, [string]$Level = 'INFO')

    $colour = switch ($Level) {
        'OK'   { 'Green' }
        'WARN' { 'Yellow' }
        'FAIL' { 'Red' }
        default { 'Cyan' }
    }
    Write-Host ("  [{0}] {1}" -f $Level, $Message) -ForegroundColor $colour
}

function Write-SectionHeader {
    param([string]$Title, [string]$Color = 'Cyan')

    Write-Host ''
    Write-Host "  $Title" -ForegroundColor $Color
    $ruleLength = [Math]::Min([Math]::Max($Title.Length, 24), 64)
    Write-Host ('  ' + ('-' * $ruleLength)) -ForegroundColor DarkGray
}

function Write-MenuOption {
    param([string]$Key, [string]$Description)

    Write-Host ("  [{0}]  " -f $Key) -ForegroundColor Cyan -NoNewline
    Write-Host $Description
}

function Add-Action {
    param([string]$Title, [string[]]$Details)

    $script:Actions.Add([pscustomobject]@{
        Title   = $Title
        Details = @($Details | Where-Object { $_ })
    })
}

function Add-Warning {
    param([string]$Message)

    if ($Message) {
        $script:Warnings.Add($Message)
        Write-Status $Message 'WARN'
    }
}

function Invoke-DeployStep {
    param([string]$Name, [scriptblock]$Operation)

    try {
        $result = & $Operation
        if ($result) {
            Write-Status $Name 'OK'
        }
        return $result
    }
    catch {
        Add-Warning "$Name niet uitgevoerd: $($_.Exception.Message)"
        return $false
    }
}

function Read-Default {
    param([string]$Prompt, [string]$Default)

    $answer = Read-Host "$Prompt [$Default]"
    if ([string]::IsNullOrWhiteSpace($answer)) {
        return $Default
    }
    return $answer.Trim()
}

function Get-ConfigArray {
    param([string]$Name)

    if (-not $script:Config) { return @() }
    $value = $script:Config.$Name
    if ($null -eq $value) { return @() }
    return @($value)
}

function Initialize-JsonConfig {
    $path = $script:ConfigPath
    $json = $null
    $pastedJson = $false
    if ([string]::IsNullOrWhiteSpace($path) -and $env:TEMP) {
        $directory = Join-Path $env:TEMP 'Lipa-Deploy'
        $candidate = Join-Path $directory 'config.json'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            $path = $candidate
        }
        elseif (-not $SkipIntake -and -not $UserPhase) {
            New-Item -Path $directory -ItemType Directory -Force -ErrorAction Stop | Out-Null
            $template = [ordered]@{
                DeviceName = ''
                CustomerName = ''
                CustomerAbbreviation = ''
                TicketNumber = ''
                CustomerUser = ''
                CustomerPassword = ''
                AdminPassword = ''
                WindowsEdition = ''
                Language = 'nl-nl'
                AppsToInstall = @()
                AppsToSkip = @()
                InstallTrendMicro = $false
                InstallOffice = $false
                OfficeEdition = 'Business'
                Notes = ''
            }
            $template | ConvertTo-Json -Depth 5 |
                Set-Content -LiteralPath $candidate -Encoding UTF8 -ErrorAction Stop
            $path = $candidate
            Write-Status "JSON-template aangemaakt: $candidate" 'INFO'
        }

        if (-not $SkipIntake -and -not $UserPhase) {
            $inputText = Read-Host "Plak JSON op één regel, geef een JSON-pad op, of druk Enter om $candidate te laden"
            if (-not [string]::IsNullOrWhiteSpace($inputText)) {
                if ($inputText.TrimStart().StartsWith('{')) {
                    $json = $inputText
                    $path = $candidate
                    $pastedJson = $true
                }
                else {
                    if (-not (Test-Path -LiteralPath $inputText -PathType Leaf)) {
                        throw "Configuratiebestand niet gevonden: $inputText"
                    }
                    $path = (Resolve-Path -LiteralPath $inputText -ErrorAction Stop).Path
                }
            }
        }
    }

    if ($path -and -not $pastedJson) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Configuratiebestand niet gevonden: $path"
        }
        $json = Get-Content -LiteralPath $path -Raw -ErrorAction Stop
        $script:ConfigPath = (Resolve-Path -LiteralPath $path -ErrorAction Stop).Path
    }
    elseif (-not $SkipIntake -and -not $UserPhase) {
        $inputText = Read-Host 'Optioneel config.json-pad of JSON op één regel (Enter = handmatige intake)'
        if (-not [string]::IsNullOrWhiteSpace($inputText)) {
            if ($inputText.TrimStart().StartsWith('{')) {
                $json = $inputText
                $script:ConfigPath = $null
            }
            else {
                if (-not (Test-Path -LiteralPath $inputText -PathType Leaf)) {
                    throw "Configuratiebestand niet gevonden: $inputText"
                }
                $script:ConfigPath = (Resolve-Path -LiteralPath $inputText -ErrorAction Stop).Path
                $json = Get-Content -LiteralPath $script:ConfigPath -Raw -ErrorAction Stop
            }
        }
    }

    if (-not $json) { return }
    try {
        $script:Config = ConvertFrom-Json -InputObject $json -ErrorAction Stop
    }
    catch {
        throw "Ongeldige JSON-configuratie: $($_.Exception.Message)"
    }
    if (-not $script:Config -or $script:Config -isnot [pscustomobject]) {
        throw 'De JSON-configuratie moet een JSON-object zijn.'
    }
    if ($pastedJson) {
        Set-Content -LiteralPath $path -Value $json -Encoding UTF8 -ErrorAction Stop
        $script:ConfigPath = (Resolve-Path -LiteralPath $path -ErrorAction Stop).Path
    }

    foreach ($mapping in @(
        @{ Config = 'DeviceName'; Script = 'ComputerName' },
        @{ Config = 'CustomerName'; Script = 'CustomerName' },
        @{ Config = 'CustomerAbbreviation'; Script = 'CustomerAbbreviation' },
        @{ Config = 'TicketNumber'; Script = 'TicketNumber' }
    )) {
        $value = $script:Config.($mapping.Config)
        $existingValue = Get-Variable -Scope Script -Name $mapping.Script -ValueOnly
        if ([string]::IsNullOrWhiteSpace([string]$existingValue) -and
            -not [string]::IsNullOrWhiteSpace([string]$value)) {
            Set-Variable -Scope Script -Name $mapping.Script -Value ([string]$value)
        }
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$script:Config.CustomerUser)) {
        $script:EndUser = [string]$script:Config.CustomerUser
    }
    if (-not $script:ModulesWereProvided) {
        $configuredModules = @()
        if ($script:Config.InstallOffice -eq $true) { $configuredModules += '2' }
        if (@(Get-ConfigArray 'AppsToInstall').Count -gt 0 -or
            $script:Config.InstallTrendMicro -eq $true) { $configuredModules += '1' }
        if ($configuredModules.Count -gt 0) {
            $script:RequestedModules = @($configuredModules | Select-Object -Unique)
            $script:ModulesWereProvided = $true
        }
    }
    if ($script:Config.Notes) {
        Add-Action 'Notities uit JSON-configuratie' @([string]$script:Config.Notes)
    }
    if ($script:Config.CustomerPassword -or $script:Config.AdminPassword) {
        Add-Warning 'De JSON-configuratie bevat accountwachtwoorden; bescherm het bestand en verwijder het na de provisioning indien het niet langer nodig is.'
    }
    Write-Status "JSON-configuratie geladen$(
        if ($script:ConfigPath) { " uit $script:ConfigPath" } else { ' uit ingevoerde JSON' }
    )." 'OK'
}

function Read-YesNo {
    param([string]$Prompt, [bool]$Default = $false)

    $hint = if ($Default) { 'J/n' } else { 'j/N' }
    while ($true) {
        $answer = (Read-Host "$Prompt [$hint]").Trim().ToLowerInvariant()
        if (-not $answer) { return $Default }
        if ($answer -in @('j', 'ja', 'y', 'yes')) { return $true }
        if ($answer -in @('n', 'nee', 'no')) { return $false }
        Write-Host 'Antwoord met j of n.' -ForegroundColor Yellow
    }
}

function Get-RandomIndex {
    param([int]$Maximum)

    if ($Maximum -le 0) {
        throw 'Maximum moet groter dan nul zijn.'
    }

    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $bytes = New-Object byte[] 4
        $range = [uint64]4294967296
        $limit = $range - ($range % [uint64]$Maximum)
        do {
            $rng.GetBytes($bytes)
            $value = [uint64][BitConverter]::ToUInt32($bytes, 0)
        } while ($value -ge $limit)

        return [int]($value % [uint64]$Maximum)
    }
    finally {
        $rng.Dispose()
    }
}

function New-SecureRandomPassword {
    $sets = @(
        'ABCDEFGHJKLMNPQRSTUVWXYZ',
        'abcdefghijkmnopqrstuvwxyz',
        '23456789',
        '!@#$%&*'
    )
    $all = $sets -join ''
    $characters = New-Object 'System.Collections.Generic.List[char]'

    foreach ($set in $sets) {
        $characters.Add($set[(Get-RandomIndex $set.Length)])
    }
    while ($characters.Count -lt 10) {
        $characters.Add($all[(Get-RandomIndex $all.Length)])
    }

    for ($i = $characters.Count - 1; $i -gt 0; $i--) {
        $j = Get-RandomIndex ($i + 1)
        $temporary = $characters[$i]
        $characters[$i] = $characters[$j]
        $characters[$j] = $temporary
    }
    return -join $characters.ToArray()
}

function Get-AccountPassword {
    param([string]$Account)

    $configuredPassword = if ($Account -ieq 'Clientadmin') {
        $script:Config.AdminPassword
    }
    elseif ($script:EndUser -and $Account -ieq $script:EndUser) {
        $script:Config.CustomerPassword
    }
    else {
        $null
    }
    if (-not [string]::IsNullOrEmpty([string]$configuredPassword)) {
        if ([string]$configuredPassword -notmatch '^.{10,}$') {
            throw "Het geconfigureerde wachtwoord voor $Account moet minstens 10 tekens bevatten."
        }
        return [pscustomobject]@{
            Secure = ConvertTo-SecureString ([string]$configuredPassword) -AsPlainText -Force
            Plain  = [string]$configuredPassword
            Generated = $false
        }
    }

    while ($true) {
        $generated = New-SecureRandomPassword
        $answer = Read-Host "Wachtwoord voor ${Account}: Enter = gegenereerd, of typ een eigen wachtwoord"

        if ([string]::IsNullOrEmpty($answer)) {
            return [pscustomobject]@{
                Secure = ConvertTo-SecureString $generated -AsPlainText -Force
                Plain  = $generated
                Generated = $true
            }
        }

        $confirmation = Read-Host 'Bevestig het eigen wachtwoord'
        if ($answer -ne $confirmation) {
            Write-Status 'Wachtwoorden komen niet overeen; probeer opnieuw.' 'WARN'
            continue
        }
        if ($answer.Length -lt 10) {
            Write-Status 'Gebruik minstens 10 tekens.' 'WARN'
            continue
        }
        return [pscustomobject]@{
            Secure = ConvertTo-SecureString $answer -AsPlainText -Force
            Plain  = $answer
            Generated = $false
        }
    }
}

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

function Start-ElevatedCopy {
    $parameterXml = [Management.Automation.PSSerializer]::Serialize($script:StartupParameters)
    $parameterBase64 = [Convert]::ToBase64String(
        [Text.Encoding]::Unicode.GetBytes($parameterXml)
    )
    $invokeParameters = '$p=[Management.Automation.PSSerializer]::Deserialize([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String(''' +
        $parameterBase64 + '''))); '

    if ($PSCommandPath -and (Test-Path -LiteralPath $PSCommandPath)) {
        $source = $invokeParameters + "& '" + $PSCommandPath.Replace("'", "''") + "' @p"
    }
    else {
        $scriptText = $script:OriginalScriptText
        if ([string]::IsNullOrWhiteSpace($scriptText)) {
            throw 'Elevation via irm | iex kon niet gestart worden. Start PowerShell als administrator en voer het opnieuw uit.'
        }
        $sourceBytes = [Text.Encoding]::UTF8.GetBytes($scriptText)
        $sourceBase64 = [Convert]::ToBase64String($sourceBytes)
        $source = $invokeParameters +
            '$s=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(''' +
            $sourceBase64 + ''')); $b=[scriptblock]::Create($s); & $b @p'
    }

    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($source))
    $hostPath = (Get-Process -Id $PID).Path
    if (-not $hostPath) {
        $hostPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    }

    Start-Process -FilePath $hostPath -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded
    ) -Verb RunAs
    return $true
}

function Get-DeviceProfile {
    $system = Get-CimInstance Win32_ComputerSystem
    $os = Get-CimInstance Win32_OperatingSystem
    $battery = @(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
    $chassisTypes = @(
        Get-CimInstance Win32_SystemEnclosure -ErrorAction SilentlyContinue |
            ForEach-Object { $_.ChassisTypes }
    )
    $portableTypes = @(8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32)

    if ($battery.Count -gt 0 -or @($chassisTypes | Where-Object { $_ -in $portableTypes }).Count -gt 0) {
        $script:FormFactor = 'Laptop/Tablet'
    }
    else {
        $script:FormFactor = 'Desktop'
    }

    if ($os.Caption -match 'Home') {
        $script:Edition = 'Home'
    }
    elseif ($os.Caption -match 'Pro') {
        $script:Edition = 'Pro'
    }
    else {
        $script:Edition = $os.Caption
    }

    return [pscustomobject]@{
        System  = $system
        OS      = $os
        Battery = $battery
    }
}

function Read-Intake {
    param($Profile)

    if ([string]::IsNullOrWhiteSpace($script:CustomerName)) {
        $script:CustomerName = if ($SkipIntake) {
            'Nieuwe klant'
        }
        else {
            Read-Default 'Klantnaam' 'Nieuwe klant'
        }
    }
    if ([string]::IsNullOrWhiteSpace($script:CustomerAbbreviation)) {
        $script:CustomerAbbreviation = if ($SkipIntake) {
            'LIPA'
        }
        else {
            Read-Default 'Klantafkorting' 'LIPA'
        }
    }
    $script:CustomerAbbreviation = $script:CustomerAbbreviation.Trim().ToUpperInvariant()
    if ([string]::IsNullOrWhiteSpace($script:TicketNumber)) {
        $script:TicketNumber = if ($SkipIntake) {
            'Geen ticketnummer opgegeven'
        }
        else {
            Read-Default 'Ticketnummer' 'Geen ticketnummer opgegeven'
        }
    }

    if ($script:CustomerAbbreviation.Length -gt 8) {
        $nameDefault = $script:CustomerAbbreviation.Substring(0, 8) + '-PC01'
    }
    else {
        $nameDefault = $script:CustomerAbbreviation + '-PC01'
    }

    if ([string]::IsNullOrWhiteSpace($script:ComputerName)) {
        if ($SkipIntake) {
            $script:ComputerName = $env:COMPUTERNAME
        }
        else {
            $suggestedName = $nameDefault
            while ($true) {
                $candidate = Read-Default 'Gewenste toestelnaam (max. 15 tekens)' $suggestedName
                if ($candidate.Length -le 15 -and
                    $candidate -match '^[A-Za-z0-9](?:[A-Za-z0-9-]{0,13}[A-Za-z0-9])?$') {
                    $script:ComputerName = $candidate.ToUpperInvariant()
                    break
                }
                Write-Status 'Ongeldige naam. Gebruik 1-15 letters, cijfers of koppeltekens; geen koppelteken vooraan of achteraan.' 'WARN'
            }
        }
    }
    else {
        $script:ComputerName = $script:ComputerName.Trim().ToUpperInvariant()
        if ($script:ComputerName.Length -gt 15 -or
            $script:ComputerName -notmatch '^[A-Za-z0-9](?:[A-Za-z0-9-]{0,13}[A-Za-z0-9])?$') {
            throw 'Ongeldige toestelnaam. Gebruik 1-15 letters, cijfers of koppeltekens; geen koppelteken vooraan of achteraan.'
        }
    }

    $createUser = if ($script:EndUser) {
        $true
    }
    elseif ($SkipIntake) {
        $false
    }
    else {
        Read-YesNo 'Een lokale eindgebruiker aanmaken? Kies nee voor Entra ID/domein' $true
    }

    if ($createUser) {
        if (-not $script:EndUser) {
            while ($true) {
                $user = (Read-Host 'Voornaam/gebruikersnaam lokale eindgebruiker').Trim()
                if ($user -match '^[A-Za-z0-9._-]{1,20}$' -and $user -ine 'Clientadmin') {
                    $script:EndUser = $user
                    break
                }
                Write-Status 'Ongeldige gebruikersnaam; Clientadmin is gereserveerd.' 'WARN'
            }
        }
        if ($script:EndUser -notmatch '^[A-Za-z0-9._-]{1,20}$' -or
            $script:EndUser -ieq 'Clientadmin') {
            throw 'Ongeldige CustomerUser in JSON-configuratie.'
        }
        if ($script:Config.CustomerRole) {
            $script:EndUserIsAdmin = ([string]$script:Config.CustomerRole) -match '^(a|admin|administrator)$'
        }
        elseif (-not $script:Config.CustomerUser) {
            $rights = (Read-Host 'Rechten: [S] Standaardgebruiker (standaard) of [A] Administrator [S]').Trim()
            $script:EndUserIsAdmin = $rights -match '^(a|admin|administrator)$'
        }
    }

    if ($script:ModulesWereProvided) {
        $invalidModules = @($script:RequestedModules | Where-Object {
            $_ -notin @('1', '2', '3', '4', '5', '6')
        })
        if ($invalidModules.Count -gt 0) {
            throw "Ongeldige modulekeuze: $($invalidModules -join ', '). Kies nummers 1 tot en met 6."
        }
        $items = @($script:RequestedModules | Select-Object -Unique)
        if ($items -contains '6' -and $items.Count -gt 1) {
            throw 'Audit-only module 6 kan niet samen met wijzigingsmodules gekozen worden.'
        }
        $script:SelectedModules = $items
        $script:IsAuditOnly = $items -contains '6'
        return
    }
    if ($SkipIntake) {
        $script:SelectedModules = @()
        $script:IsAuditOnly = $false
        return
    }

    Write-SectionHeader 'TOESTEL EN SOFTWARE'
    Write-Host "  Detectie: $($Profile.OS.Caption), editie $script:Edition, toesteltype $script:FormFactor"
    Write-Host ''
    Write-Host '  SOFTWAREMODULES' -ForegroundColor DarkGray
    Write-MenuOption '1' 'Basissoftware'
    Write-MenuOption '2' 'Microsoft 365 Apps'
    Write-MenuOption '3' 'Belgische e-ID'
    Write-MenuOption '4' 'Bloatware verwijderen'
    Write-MenuOption '5' 'Domein/VPN'
    Write-MenuOption '6' 'Alleen audit'

    while ($true) {
        $selection = (Read-Host 'Kies nummers gescheiden door komma, bv. 1,2,5 (standaard 1,2)').Trim()
        if (-not $selection) { $selection = '1,2' }

        $items = @($selection -split '[,\s]+' | Where-Object { $_ })
        if (@($items | Where-Object { $_ -notmatch '^[1-6]$' }).Count -gt 0) {
            Write-Status 'Kies enkel nummers 1 tot en met 6.' 'WARN'
            continue
        }

        $items = @($items | Select-Object -Unique)
        if ($items -contains '6' -and $items.Count -gt 1) {
            Write-Status 'Audit-only kan niet samen met wijzigingsmodules gekozen worden.' 'WARN'
            continue
        }

        $script:SelectedModules = $items
        $script:IsAuditOnly = $items -contains '6'
        break
    }
}

function Ensure-GroupMembership {
    param([string]$User, [string]$GroupSid)

    $members = @(Get-LocalGroupMember -SID $GroupSid -ErrorAction Stop)
    $found = @($members | Where-Object {
        (($_.Name -split '\\')[-1]) -ieq $User
    }).Count -gt 0

    if (-not $found) {
        Add-LocalGroupMember -SID $GroupSid -Member $User -ErrorAction Stop
    }
}

function Set-OneLocalAccount {
    param(
        [string]$User,
        [Security.SecureString]$Password,
        [bool]$IsAdmin,
        [bool]$PasswordNeverExpires
    )

    $existing = Get-LocalUser -Name $User -ErrorAction SilentlyContinue
    if ($existing) {
        if (-not (Read-YesNo "Account $User bestaat al. Wachtwoord en rechten aanpassen?" $false)) {
            throw "Account $User bestaat al en werd niet aangepast."
        }
        Set-LocalUser -Name $User -Password $Password `
            -PasswordNeverExpires $PasswordNeverExpires -ErrorAction Stop
        Enable-LocalUser -Name $User -ErrorAction Stop
    }
    else {
        New-LocalUser -Name $User -Password $Password -AccountNeverExpires `
            -PasswordNeverExpires:$PasswordNeverExpires -ErrorAction Stop | Out-Null
    }

    if ($IsAdmin) {
        Ensure-GroupMembership $User 'S-1-5-32-544'
    }
    else {
        $admins = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop)
        if (@($admins | Where-Object { (($_.Name -split '\\')[-1]) -ieq $User }).Count -gt 0) {
            Remove-LocalGroupMember -SID 'S-1-5-32-544' -Member $User -ErrorAction Stop
        }
        Ensure-GroupMembership $User 'S-1-5-32-545'
    }
}

function Test-LocalEndUserAccount {
    if (-not $script:EndUser -or
        -not (Get-Command Get-LocalUser -ErrorAction SilentlyContinue)) {
        return $false
    }
    return [bool](Get-LocalUser -Name $script:EndUser -ErrorAction SilentlyContinue)
}

function Set-LocalAccounts {
    if (-not (Get-Command Get-LocalUser -ErrorAction SilentlyContinue)) {
        throw 'De LocalAccounts-module ontbreekt. Start 64-bit PowerShell als administrator.'
    }

    $adminPassword = Get-AccountPassword 'Clientadmin'
    Set-OneLocalAccount 'Clientadmin' $adminPassword.Secure $true $true
    if ($adminPassword.Generated) {
        Write-Host "Eenmalig gegenereerd Clientadmin-wachtwoord (bewaar veilig): $($adminPassword.Plain)" -ForegroundColor Yellow
    }
    $script:Credentials.Add([pscustomobject]@{
        User = 'Clientadmin'
    })
    Add-Action 'Lokaal beheerdersaccount ingesteld' @(
        'Clientadmin is actief en het wachtwoord verloopt niet.'
    )

    if ($script:EndUser) {
        $userPassword = Get-AccountPassword $script:EndUser
        Set-OneLocalAccount $script:EndUser $userPassword.Secure $script:EndUserIsAdmin $false
        if ($userPassword.Generated) {
            Write-Host "Eenmalig gegenereerd wachtwoord voor $($script:EndUser) (bewaar veilig): $($userPassword.Plain)" -ForegroundColor Yellow
        }
        $script:Credentials.Add([pscustomobject]@{
            User = $script:EndUser
        })
        $role = if ($script:EndUserIsAdmin) { 'Administrator' } else { 'Standaardgebruiker' }
        Add-Action 'Lokale eindgebruiker ingesteld' @("$($script:EndUser): $role.")
    }
}

function Set-PasswordPolicy {
    if ($script:Edition -eq 'Pro') {
        $config = Join-Path $env:TEMP ('Lipa-Policy-' + [guid]::NewGuid().ToString('N') + '.inf')
        $database = Join-Path $env:TEMP ('Lipa-Policy-' + [guid]::NewGuid().ToString('N') + '.sdb')

        try {
            & secedit.exe /export /cfg $config /areas SECURITYPOLICY | Out-Null
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path $config)) {
                throw "secedit export gaf exitcode $LASTEXITCODE."
            }

            $content = Get-Content -LiteralPath $config -Raw
            if ($content -notmatch '(?m)^MinimumPasswordLength\s*=') {
                throw 'secedit-config bevat geen MinimumPasswordLength-instelling.'
            }
            if ($content -notmatch '(?m)^PasswordComplexity\s*=') {
                throw 'secedit-config bevat geen PasswordComplexity-instelling.'
            }

            $content = [regex]::Replace($content, '(?m)^MinimumPasswordLength\s*=.*$', 'MinimumPasswordLength = 10')
            $content = [regex]::Replace($content, '(?m)^PasswordComplexity\s*=.*$', 'PasswordComplexity = 1')
            Set-Content -LiteralPath $config -Value $content -Encoding Unicode

            & secedit.exe /configure /db $database /cfg $config /areas SECURITYPOLICY | Out-Null
            if ($LASTEXITCODE -ne 0) {
                throw "secedit configure gaf exitcode $LASTEXITCODE."
            }

            Add-Action 'Lokaal wachtwoordbeleid ingesteld' @(
                'Minimumlengte 10 tekens en complexiteit ingeschakeld via lokaal beveiligingsbeleid.'
            )
        }
        finally {
            Remove-Item -LiteralPath $config, $database -Force -ErrorAction SilentlyContinue
        }
    }
    else {
        & net.exe accounts /minpwlen:10 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "net accounts gaf exitcode $LASTEXITCODE."
        }
        Add-Action 'Lokaal wachtwoordbeleid ingesteld' @(
            'Minimumlengte 10 tekens via net accounts; Windows Home dwingt geen complexiteit af.'
        )
    }

    return $true
}

function New-UpdateReservePartition {
    Invoke-DeployStep 'Update-reservepartitie controleren' {
        $systemDrive = Get-Volume -DriveLetter C -ErrorAction Stop
        if ($systemDrive.SizeRemaining -le 100GB) {
            Add-Action 'Update-reservepartitie overgeslagen' @(
                'C: heeft niet meer dan 100 GB vrije ruimte.'
            )
            return $true
        }

        $systemPartition = Get-Partition -DriveLetter C -ErrorAction Stop
        $disk = Get-Disk -Number $systemPartition.DiskNumber -ErrorAction Stop
        if ($disk.IsReadOnly -or $disk.IsOffline -or $disk.PartitionStyle -eq 'RAW') {
            Add-Action 'Update-reservepartitie overgeslagen' @(
                'De systeemschijf is niet beschikbaar voor een veilige partitie-aanpassing.'
            )
            return $true
        }
        if (@(Get-Volume -ErrorAction SilentlyContinue |
                Where-Object { $_.FileSystemLabel -in @('UpdateReserve', 'RecoveryBuffer') }).Count -gt 0) {
            Add-Action 'Update-reservepartitie gecontroleerd' @(
                'Er bestaat al een verborgen partitie van minimaal 14 GB.'
            )
            return $true
        }

        $bitLockerActive = $false
        if (Get-Command Get-BitLockerVolume -ErrorAction SilentlyContinue) {
            $volume = Get-BitLockerVolume -MountPoint 'C:' -ErrorAction Stop
            $bitLockerActive = $volume.VolumeStatus -ne 'FullyDecrypted' -or
                $volume.ProtectionStatus -eq 'On'
        }
        else {
            $manageBde = Join-Path $env:SystemRoot 'System32\manage-bde.exe'
            if (-not (Test-Path -LiteralPath $manageBde)) {
                Add-Warning 'BitLocker-status kan niet worden vastgesteld; partitie-aanpassing uit veiligheid overgeslagen.'
                return $true
            }
            $status = & $manageBde -status C: 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) {
                Add-Warning 'BitLocker-statuscontrole is mislukt; partitie-aanpassing uit veiligheid overgeslagen.'
                return $true
            }
            $knownStatus = $status -match '(?i)Fully Encrypted|Fully Decrypted|Encryption in Progress|Protection Status:\s*Protection (On|Off)|Volledig versleuteld|Volledig ontsleuteld|Beveiligingsstatus:\s*Beveiliging (aan|uit)'
            if (-not $knownStatus) {
                Add-Warning 'BitLocker-status is niet herkenbaar; partitie-aanpassing uit veiligheid overgeslagen.'
                return $true
            }
            $bitLockerActive = $status -match '(?i)Fully Encrypted|Encryption in Progress|Protection Status:\s*Protection On|Volledig versleuteld|Beveiligingsstatus:\s*Beveiliging aan'
        }
        if ($bitLockerActive) {
            Add-Action 'Update-reservepartitie overgeslagen' @(
                'BitLocker is actief; de systeempartitie is niet aangepast.'
            )
            return $true
        }

        $partition = Get-Partition -DriveLetter C -ErrorAction Stop
        $supported = Get-PartitionSupportedSize -DriveLetter C -ErrorAction Stop
        $targetSize = $partition.Size - 15GB
        if ($targetSize -lt $supported.SizeMin) {
            Add-Action 'Update-reservepartitie overgeslagen' @(
                'De systeempartitie kan niet veilig met 15 GB worden verkleind.'
            )
            return $true
        }

        $reserve = $null
        $shrunk = $false
        try {
            Resize-Partition -DriveLetter C -Size $targetSize -ErrorAction Stop
            $shrunk = $true
            $reserve = New-Partition -DiskNumber $disk.Number -Size 15GB `
                -IsHidden -NoDefaultDriveLetter -ErrorAction Stop
            Format-Volume -Partition $reserve -FileSystem NTFS `
                -NewFileSystemLabel 'UpdateReserve' -Confirm:$false `
                -ErrorAction Stop | Out-Null
        }
        catch {
            if ($reserve) {
                try {
                    Remove-Partition -InputObject $reserve -Confirm:$false -ErrorAction Stop
                }
                catch {
                    Add-Warning "Onvolledige reservepartitie kon niet worden verwijderd: $($_.Exception.Message)"
                }
            }
            if ($shrunk) {
                try {
                    $currentSupported = Get-PartitionSupportedSize -DriveLetter C -ErrorAction Stop
                    Resize-Partition -DriveLetter C -Size $currentSupported.SizeMax -ErrorAction Stop
                }
                catch {
                    Add-Warning "C: kon na mislukte partitie-aanmaak niet automatisch worden uitgebreid: $($_.Exception.Message)"
                }
            }
            throw
        }

        Add-Action 'Update-reservepartitie aangemaakt' @(
            '15 GB NTFS-partitie zonder stationsletter aangemaakt; label UpdateReserve.'
        )
        return $true
    } | Out-Null
}

function Register-UserPhaseTask {
    if (-not $script:EndUser) { return }

    $directory = Join-Path $env:ProgramData 'LipaICT'
    $scriptPath = Join-Path $directory 'Lipa-Deploy.ps1'
    $userConfigPath = Join-Path $directory 'Lipa-UserPhase.json'
    New-Item -Path $directory -ItemType Directory -Force -ErrorAction Stop | Out-Null

    if ($PSCommandPath -and (Test-Path -LiteralPath $PSCommandPath -PathType Leaf)) {
        Copy-Item -LiteralPath $PSCommandPath -Destination $scriptPath -Force -ErrorAction Stop
    }
    elseif (-not [string]::IsNullOrWhiteSpace($script:OriginalScriptText)) {
        Set-Content -LiteralPath $scriptPath -Value $script:OriginalScriptText `
            -Encoding UTF8 -ErrorAction Stop
    }
    else {
        throw 'Het scriptpad voor de latere klantfase kon niet worden vastgesteld.'
    }

    $safeConfig = [ordered]@{
        InstallBasicSoftware = ($script:SelectedModules -contains '1')
        InstallOffice = ($script:SelectedModules -contains '2' -or
            $script:Config.InstallOffice -eq $true)
        OfficeEdition = $script:Config.OfficeEdition
        Language = $script:Config.Language
        AppsToInstall = @(Get-ConfigArray 'AppsToInstall')
        AppsToSkip = @(Get-ConfigArray 'AppsToSkip')
        InstallTrendMicro = ($script:Config.InstallTrendMicro -eq $true)
    }
    $safeConfig | ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath $userConfigPath -Encoding UTF8 -ErrorAction Stop

    & icacls.exe $directory '/inheritance:r' '/grant:r' `
        '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' `
        '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Machtigingen op $directory konden niet veilig worden ingesteld (icacls exitcode $LASTEXITCODE)."
    }

    $account = Get-LocalUser -Name $script:EndUser -ErrorAction Stop
    $sid = $account.SID.Value
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $sid
    $hostPath = (Get-Process -Id $PID).Path
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -UserPhase -ConfigPath "{1}"' -f `
        $scriptPath, $userConfigPath
    $action = New-ScheduledTaskAction -Execute $hostPath -Argument $arguments
    $principal = New-ScheduledTaskPrincipal -UserId $sid -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName 'Lipa-Endpoint-UserPhase' -Action $action `
        -Trigger $trigger -Principal $principal -Force -ErrorAction Stop | Out-Null
    Add-Action 'Klantprofiel-fase ingepland' @(
        'Start eenmalig na interactieve aanmelding van de klant; er worden geen wachtwoorden voor AutoLogon opgeslagen.'
    )
}

function Set-UserProfileConfiguration {
    $configured = Invoke-DeployStep 'Klantprofiel en bureaublad configureren' {
        $userDesktop = [Environment]::GetFolderPath('Desktop')
        $publicDesktop = [Environment]::GetFolderPath('CommonDesktopDirectory')
        $patterns = @(
            '*Xbox*.lnk', '*McAfee*.lnk', '*Norton*.lnk', '*WildTangent*.lnk',
            '*TikTok*.lnk', '*Disney*.lnk', '*Spotify*.lnk', '*Candy Crush*.lnk',
            '*Solitaire*.lnk'
        )
        foreach ($desktop in @($publicDesktop, $userDesktop) | Select-Object -Unique) {
            if (-not $desktop -or -not (Test-Path -LiteralPath $desktop)) { continue }
            foreach ($pattern in $patterns) {
                Get-ChildItem -LiteralPath $desktop -Filter $pattern -File `
                    -ErrorAction SilentlyContinue |
                    Remove-Item -Force -ErrorAction Stop
            }
        }

        if (-not $userDesktop) { $userDesktop = Join-Path $env:USERPROFILE 'Desktop' }
        New-Item -Path $userDesktop -ItemType Directory -Force -ErrorAction Stop | Out-Null
        $shortcut = Join-Path $userDesktop 'Helpdesk Lipa ICT.url'
        Set-Content -LiteralPath $shortcut `
            -Value "[InternetShortcut]`r`nURL=$script:HelpdeskUrl" `
            -Encoding ASCII -ErrorAction Stop

        $advanced = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
        New-Item -Path $advanced -Force -ErrorAction Stop | Out-Null
        Set-ItemProperty -Path $advanced -Name TaskbarDa -Value 0 -Type DWord -Force -ErrorAction Stop
        Set-ItemProperty -Path $advanced -Name TaskbarMn -Value 0 -Type DWord -Force -ErrorAction Stop
        Set-ItemProperty -Path $advanced -Name ShowCopilotButton -Value 0 -Type DWord -Force -ErrorAction Stop
        Set-ItemProperty -Path $advanced -Name SearchboxTaskbarMode -Value 1 -Type DWord -Force -ErrorAction Stop
        Add-Action 'Klantprofiel ingesteld' @(
            'Bureaubladsnelkoppelingen opgeschoond, Helpdesk Lipa ICT toegevoegd en Windows-taakbalk ingesteld.'
        )
        return $true
    }
    if (-not $configured) {
        throw 'De klantprofielconfiguratie is niet voltooid; de geplande taak blijft beschikbaar voor een nieuwe poging.'
    }

    if ($script:Config.InstallOffice -eq $true) { Install-Office365 }
    if ($script:Config.InstallBasicSoftware -eq $true -or
        @(Get-ConfigArray 'AppsToInstall').Count -gt 0) {
        Install-BasicSoftware
    }

    Unregister-ScheduledTask -TaskName 'Lipa-Endpoint-UserPhase' `
        -Confirm:$false -ErrorAction SilentlyContinue
}

function Set-SystemBaseline {
    Invoke-DeployStep 'Lokale accounts instellen' {
        Set-LocalAccounts
        return $true
    } | Out-Null

    New-UpdateReservePartition

    Invoke-DeployStep 'Fabrikantsoftware installeren' {
        Install-VendorProvisioningTools
        return $true
    } | Out-Null

    Invoke-DeployStep 'Wachtwoordbeleid instellen' {
        Set-PasswordPolicy
    } | Out-Null

    Invoke-DeployStep 'Computernaam instellen' {
        if ($env:COMPUTERNAME -ne $script:ComputerName) {
            Rename-Computer -NewName $script:ComputerName -Force -ErrorAction Stop
            $script:NeedReboot = $true
            Add-Action 'Toestelnaam ingesteld' @(
                "Nieuwe naam: $script:ComputerName; herstart vereist."
            )
        }
        else {
            Add-Action 'Toestelnaam gecontroleerd' @("Toestel heet al $script:ComputerName.")
        }
        return $true
    } | Out-Null

    Invoke-DeployStep 'Snel opstarten uitschakelen' {
        $path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power'
        Set-ItemProperty -Path $path -Name HiberbootEnabled -Value 0 `
            -Type DWord -Force -ErrorAction Stop
        Add-Action 'Snel opstarten uitgeschakeld' @('HiberbootEnabled staat op 0.')
        return $true
    } | Out-Null

    Invoke-DeployStep 'Tijd en tijdzone synchroniseren' {
        Set-TimeZone -Id 'Romance Standard Time' -ErrorAction Stop
        Set-Service -Name w32time -StartupType Automatic -ErrorAction Stop
        Start-Service -Name w32time -ErrorAction Stop
        & w32tm.exe /resync | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "w32tm /resync gaf exitcode $LASTEXITCODE."
        }
        Add-Action 'Tijd en tijdzone ingesteld' @(
            'Tijdzone Brussel; Windows-tijdsynchronisatie uitgevoerd.'
        )
        return $true
    } | Out-Null

    Invoke-DeployStep 'Helpdesk-snelkoppeling maken' {
        $desktop = [Environment]::GetFolderPath('CommonDesktopDirectory')
        if (-not $desktop) { $desktop = Join-Path $env:PUBLIC 'Desktop' }
        if (-not (Test-Path $desktop)) {
            New-Item -Path $desktop -ItemType Directory -Force | Out-Null
        }
        $path = Join-Path $desktop 'Helpdesk Lipa ICT.url'
        Set-Content -LiteralPath $path `
            -Value "[InternetShortcut]`r`nURL=$script:HelpdeskUrl" `
            -Encoding ASCII -ErrorAction Stop
        Add-Action 'Helpdesk-snelkoppeling aangemaakt' @(
            "Openbare bureaubladsnelkoppeling verwijst naar $script:HelpdeskUrl."
        )
        return $true
    } | Out-Null

    Invoke-DeployStep 'Promotie-snelkoppelingen opruimen' {
        $desktop = [Environment]::GetFolderPath('CommonDesktopDirectory')
        $patterns = @(
            '*Xbox*.lnk', '*McAfee*.lnk', '*WildTangent*.lnk',
            '*TikTok*.lnk', '*Disney*.lnk', '*Candy Crush*.lnk'
        )
        $removed = New-Object 'System.Collections.Generic.List[string]'

        if ($desktop -and (Test-Path $desktop)) {
            foreach ($pattern in $patterns) {
                Get-ChildItem -LiteralPath $desktop -Filter $pattern -File `
                    -ErrorAction SilentlyContinue |
                    ForEach-Object {
                        Remove-Item -LiteralPath $_.FullName -Force -ErrorAction Stop
                        $removed.Add($_.Name)
                    }
            }
        }

        if ($removed.Count -gt 0) {
            Add-Action 'Promotie-snelkoppelingen verwijderd' @($removed.ToArray())
        }
        else {
            Add-Action 'Openbaar bureaublad gecontroleerd' @(
                'Geen snelkoppelingen uit de beperkte promotielijst gevonden.'
            )
        }
        return $true
    } | Out-Null

    Invoke-DeployStep 'Consumenten-bloatware opruimen' {
        Remove-CuratedBloatware
    } | Out-Null
}

function Install-WingetPackage {
    param([string]$Id, [string]$DisplayName)

    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) {
        Add-Warning "winget ontbreekt; $DisplayName is niet geïnstalleerd."
        return $false
    }

    & winget.exe install --id $Id --exact --silent `
        --accept-package-agreements --accept-source-agreements `
        --disable-interactivity
    $code = $LASTEXITCODE

    if ($code -eq 0 -or $code -eq -1978335189) {
        Add-Action "$DisplayName geïnstalleerd" @("winget-pakket: $Id.")
        Write-Status "$DisplayName geïnstalleerd of was al aanwezig." 'OK'
        return $true
    }

    Add-Warning "$DisplayName niet geïnstalleerd (winget exitcode $code)."
    return $false
}

function Install-BasicSoftware {
    $packages = @(
        @{ Id = 'Google.Chrome'; Name = 'Google Chrome' },
        @{ Id = 'Mozilla.Firefox'; Name = 'Mozilla Firefox' },
        @{ Id = 'Adobe.Acrobat.Reader.64-bit'; Name = 'Adobe Acrobat Reader DC' },
        @{ Id = 'Foxit.FoxitReader'; Name = 'Foxit Reader' },
        @{ Id = '7zip.7zip'; Name = '7-Zip' },
        @{ Id = 'VideoLAN.VLC'; Name = 'VLC' }
    )

    $skip = @(Get-ConfigArray 'AppsToSkip' | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() })
    $configuredInstall = @(Get-ConfigArray 'AppsToInstall')
    if ($configuredInstall.Count -gt 0) {
        $selectedPackages = @($packages | Where-Object {
            $configuredInstall -contains $_.Id -or
            $configuredInstall -contains $_.Name -or
            $configuredInstall -contains ($_.Name -replace '\s+', '')
        })
        $unknown = @($configuredInstall | Where-Object {
            $requested = ([string]$_).Trim().ToLowerInvariant()
            @($packages | Where-Object {
                $_.Id.ToLowerInvariant() -eq $requested -or
                $_.Name.ToLowerInvariant() -eq $requested -or
                ($_.Name -replace '\s+', '').ToLowerInvariant() -eq $requested
            }).Count -eq 0
        })
        foreach ($app in $unknown) {
            Add-Warning "Onbekende AppsToInstall-waarde '$app' is overgeslagen."
        }
    }
    else {
        $selectedPackages = @($packages | Select-Object -First 3)
        foreach ($package in @($packages | Select-Object -Skip 3)) {
            if ($skip -notcontains $package.Name.ToLowerInvariant() -and
                $skip -notcontains $package.Id.ToLowerInvariant() -and
                $skip -notcontains ($package.Name -replace '\s+', '').ToLowerInvariant() -and
                (Read-YesNo "$($package.Name) ook installeren?" $false)) {
                $selectedPackages += $package
            }
        }
    }

    foreach ($package in $selectedPackages) {
        $normalizedName = $package.Name.ToLowerInvariant()
        if ($skip -contains $normalizedName -or
            $skip -contains $package.Id.ToLowerInvariant() -or
            $skip -contains ($package.Name -replace '\s+', '').ToLowerInvariant()) {
            continue
        }
        Invoke-DeployStep "$($package.Name) installeren" {
            return (Install-WingetPackage $package.Id $package.Name)
        } | Out-Null
    }

    if ($script:Config.InstallTrendMicro -eq $true) {
        Add-Warning 'InstallTrendMicro is actief, maar er is geen veilige generieke winget-pakket-ID voor de klanttenant; installeer de door de klant goedgekeurde Trend Micro-agent.'
    }
}

function Install-Office365 {
    Invoke-DeployStep 'Microsoft 365 Apps installeren' {
        $directory = Join-Path $env:TEMP (
            'Lipa-Office-' + [guid]::NewGuid().ToString('N')
        )
        New-Item -Path $directory -ItemType Directory -Force | Out-Null
        $setup = Join-Path $directory 'setup.exe'
        $config = Join-Path $directory 'config.xml'

        try {
            if ($PSVersionTable.PSVersion.Major -lt 6) {
                [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            }

            Invoke-WebRequest `
                -Uri 'https://officecdn.microsoft.com/pr/wsus/setup.exe' `
                -OutFile $setup -UseBasicParsing -ErrorAction Stop

            if (-not (Test-Path $setup) -or (Get-Item $setup).Length -lt 100KB) {
                throw 'Gedownloade Office Setup ontbreekt of is onverwacht klein.'
            }

            $signature = Get-AuthenticodeSignature -FilePath $setup
            if ($signature.Status -ne 'Valid') {
                throw "Handtekening van Office Setup is niet geldig: $($signature.Status)."
            }

            $officeEdition = 'O365BusinessRetail'
            if ($script:Config.OfficeEdition) {
                $edition = ([string]$script:Config.OfficeEdition).Trim()
                if ($edition -match '^(?i:Business|O365BusinessRetail)$') {
                    $officeEdition = 'O365BusinessRetail'
                }
                elseif ($edition -match '^(?i:ProPlus|Professional|O365ProPlusRetail)$') {
                    $officeEdition = 'O365ProPlusRetail'
                }
                else {
                    throw "Ongeldige OfficeEdition '$edition'. Gebruik O365BusinessRetail of O365ProPlusRetail."
                }
            }
            $language = 'nl-nl'
            if ($script:Config.Language) {
                $language = ([string]$script:Config.Language).Trim().ToLowerInvariant()
                if ($language -notmatch '^[a-z]{2,3}-[a-z]{2,4}$') {
                    throw "Ongeldige Language-waarde '$language'. Gebruik bijvoorbeeld nl-nl of en-us."
                }
            }
            $xml = @"
<Configuration>
  <Add OfficeClientEdition="64" Channel="Current">
    <Product ID="$officeEdition">
      <Language ID="$language" />
    </Product>
  </Add>
  <Display Level="None" AcceptEULA="TRUE" />
  <Property Name="AUTOACTIVATE" Value="1" />
</Configuration>
"@
            Set-Content -LiteralPath $config -Value $xml -Encoding UTF8
            $process = Start-Process -FilePath $setup `
                -ArgumentList @('/configure', "`"$config`"") -Wait -PassThru

            if ($process.ExitCode -ne 0) {
                throw "Office Setup gaf exitcode $($process.ExitCode)."
            }

            Add-Action 'Microsoft 365 Apps geïnstalleerd' @(
                "$officeEdition, 64-bit, Current-kanaal, taal $language."
            )
            return $true
        }
        finally {
            if (Test-Path $directory) {
                Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    } | Out-Null
}

function Install-EidSoftware {
    Invoke-DeployStep 'Belgische e-ID software installeren' {
        $middleware = Install-WingetPackage `
            'BelgianGovernment.eIDmiddleware' 'Belgische e-ID middleware'
        $viewer = Install-WingetPackage `
            'BelgianGovernment.eIDViewer' 'Belgische e-ID Viewer'

        if (-not ($middleware -or $viewer)) {
            throw 'Geen e-ID-pakket werd geïnstalleerd.'
        }

        $service = Get-Service -Name SCardSvr -ErrorAction SilentlyContinue
        if ($service) {
            if ($service.Status -ne 'Running') {
                Start-Service -Name SCardSvr -ErrorAction Stop
            }
            Add-Action 'Kaartlezer-service gecontroleerd' @(
                'Smart Card-service (SCardSvr) draait.'
            )
        }
        else {
            Add-Warning 'Smart Card-service (SCardSvr) is niet beschikbaar.'
        }
        return $true
    } | Out-Null
}

function Remove-CuratedBloatware {
    $patterns = @(
        '*CandyCrush*', '*BubbleWitch*', '*FarmVille*',
        '*MarchofEmpires*', '*TikTok*', '*Disney*',
        '*McAfee*', '*Norton*', '*WildTangent*', '*Spotify*',
        '*Solitaire*', '*XboxGamingOverlay*', '*XboxGameOverlay*',
        '*XboxSpeechToTextOverlay*'
    )
    $removed = New-Object 'System.Collections.Generic.List[string]'

    foreach ($pattern in $patterns) {
        $apps = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like $pattern })

        foreach ($app in $apps) {
            try {
                Remove-AppxPackage -Package $app.PackageFullName -AllUsers -ErrorAction Stop
                $removed.Add($app.Name)
            }
            catch {
                Add-Warning "Appx-pakket $($app.Name) niet verwijderd: $($_.Exception.Message)"
            }
        }

        $provisioned = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -like $pattern })

        foreach ($app in $provisioned) {
            try {
                Remove-AppxProvisionedPackage -Online -PackageName $app.PackageName `
                    -ErrorAction Stop | Out-Null
                if (-not $removed.Contains($app.DisplayName)) {
                    $removed.Add($app.DisplayName)
                }
            }
            catch {
                Add-Warning "Voorzien pakket $($app.DisplayName) niet verwijderd: $($_.Exception.Message)"
            }
        }
    }

    if ($removed.Count -gt 0) {
        Add-Action 'Geselecteerde promotie-apps verwijderd' @($removed.ToArray())
    }
    else {
        Add-Action 'Bloatware gecontroleerd' @(
            'Geen verwijderbare pakketten uit de beperkte lijst gevonden.'
        )
    }
    return $true
}

function Invoke-VpnPreparation {
    if (Read-YesNo 'OpenVPN Connect installeren?' $false) {
        Invoke-DeployStep 'OpenVPN Connect installeren' {
            return (Install-WingetPackage `
                'OpenVPNTechnologies.OpenVPNConnect' 'OpenVPN Connect')
        } | Out-Null
    }
    else {
        Add-Action 'VPN-voorbereiding uitgevoerd' @(
            'Geen VPN-client geïnstalleerd; huidige domein- en netwerkstatus wordt gerapporteerd.'
        )
    }
}

function Test-SystemRebootPending {
    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    )
    return @($paths | Where-Object { Test-Path -LiteralPath $_ }).Count -gt 0
}

function Invoke-WindowsUpdates {
    Invoke-DeployStep 'Windows Updates controleren en starten' {
        $module = Get-Module -ListAvailable -Name PSWindowsUpdate |
            Select-Object -First 1

        if ($module) {
            Import-Module PSWindowsUpdate -ErrorAction Stop
            $updates = @(Get-WindowsUpdate -ErrorAction Stop)

            if ($updates.Count -eq 0) {
                $script:UpdateNote = 'PSWindowsUpdate vond geen openstaande updates.'
                Add-Action 'Windows Updates gecontroleerd' @($script:UpdateNote)
            }
            else {
                Install-WindowsUpdate -AcceptAll -IgnoreReboot -Confirm:$false `
                    -ErrorAction Stop | Out-Null
                if (Test-SystemRebootPending) { $script:NeedReboot = $true }
                $script:UpdateNote = "$($updates.Count) openstaande update(s) via PSWindowsUpdate aangeboden."
                Add-Action 'Windows Updates gestart' @($script:UpdateNote)
            }
            return $true
        }

        $session = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        $search = $searcher.Search("IsInstalled=0 and Type='Software' and IsHidden=0")

        if ($search.Updates.Count -eq 0) {
            $script:UpdateNote = 'Geen openstaande software-updates gevonden.'
            Add-Action 'Windows Updates gecontroleerd' @($script:UpdateNote)
            return $true
        }

        $collection = New-Object -ComObject Microsoft.Update.UpdateColl
        foreach ($update in $search.Updates) {
            if (-not $update.EulaAccepted) { $update.AcceptEula() }
            [void]$collection.Add($update)
        }

        $downloader = $session.CreateUpdateDownloader()
        $downloader.Updates = $collection
        $downloadResult = $downloader.Download()
        if ($downloadResult.ResultCode -notin @(2, 3)) {
            throw "Windows Update-download gaf resultaatcode $($downloadResult.ResultCode)."
        }

        $installer = $session.CreateUpdateInstaller()
        $installer.Updates = $collection
        $installResult = $installer.Install()
        if ($installResult.ResultCode -notin @(2, 3)) {
            throw "Windows Update-installatie gaf resultaatcode $($installResult.ResultCode)."
        }

        if ($installResult.RebootRequired) { $script:NeedReboot = $true }
        $script:UpdateNote = "$($collection.Count) update(s) via de native Windows Update-API verwerkt."
        Add-Action 'Windows Updates gestart' @($script:UpdateNote)
        return $true
    } | Out-Null
}

function Start-VendorUpdateTools {
    $tools = @(
        @{
            Path = "$env:ProgramFiles\HP\HP Image Assistant\HPImageAssistant.exe"
            Args = '/Operation:Analyze /Category:All'
            Name = 'HP Image Assistant'
        },
        @{
            Path = "${env:ProgramFiles(x86)}\HP\HP Image Assistant\HPImageAssistant.exe"
            Args = '/Operation:Analyze /Category:All'
            Name = 'HP Image Assistant'
        },
        @{
            Path = "$env:ProgramFiles\Dell\CommandUpdate\dcu-cli.exe"
            Args = '/scan'
            Name = 'Dell Command Update'
        },
        @{
            Path = "${env:ProgramFiles(x86)}\Dell\CommandUpdate\dcu-cli.exe"
            Args = '/scan'
            Name = 'Dell Command Update'
        }
    )

    foreach ($tool in $tools) {
        if (Test-Path -LiteralPath $tool.Path) {
            try {
                Start-Process -FilePath $tool.Path -ArgumentList $tool.Args `
                    -Wait -ErrorAction Stop
                Add-Action 'Vendor-updatetool gestart' @("$($tool.Name): scan gestart.")
            }
            catch {
                Add-Warning "$($tool.Name) kon niet starten: $($_.Exception.Message)"
            }
        }
    }

    $hpRoots = @("$env:ProgramFiles\HP", "${env:ProgramFiles(x86)}\HP") |
        Where-Object { Test-Path $_ }
    if ($hpRoots.Count -gt 0) {
        $assistant = Get-ChildItem -Path $hpRoots -Filter 'HPSupportAssistant.exe' `
            -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1

        if ($assistant) {
            try {
                Start-Process -FilePath $assistant.FullName -ErrorAction Stop
                Add-Action 'HP Support Assistant gestart' @('Toepassing geopend.')
            }
            catch {
                Add-Warning "HP Support Assistant kon niet starten: $($_.Exception.Message)"
            }
        }
    }
}

function Install-VendorProvisioningTools {
    $system = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
    $manufacturer = ([string]$system.Manufacturer).Trim()
    $model = [string]$system.Model
    if ($manufacturer -match '(?i)HP|Hewlett.?Packard') {
        Install-WingetPackage '9WZDNCRFHVN5' 'HP Support Assistant' | Out-Null
        if (Read-YesNo 'HP Image Assistant ook installeren voor driveranalyse?' $false) {
            Install-WingetPackage 'HP.ImageAssistant' 'HP Image Assistant' | Out-Null
        }
        if (Read-YesNo 'HP Client Management Script Library installeren?' $false) {
            Invoke-DeployStep 'HP Client Management Script Library installeren' {
                if (-not (Get-Command Install-Module -ErrorAction SilentlyContinue)) {
                    throw 'PowerShellGet/Install-Module ontbreekt.'
                }
                Install-Module -Name HPCMSL -Repository PSGallery -Scope AllUsers `
                    -Force -Confirm:$false -ErrorAction Stop
                Add-Action 'HP Client Management Script Library geïnstalleerd' @(
                    'HPCMSL geïnstalleerd vanuit PowerShell Gallery.'
                )
                return $true
            } | Out-Null
        }
    }
    elseif ($manufacturer -match '(?i)Lenovo') {
        if ($model -match '(?i)ThinkPad|ThinkCentre|ThinkBook') {
            Install-WingetPackage '9NR5B8GVVM13' 'Lenovo Commercial Vantage' | Out-Null
        }
        elseif ($model -match '(?i)IdeaPad|IdeaCentre|Yoga|Legion') {
            Install-WingetPackage '9WZDNCRFJ4MV' 'Lenovo Vantage' | Out-Null
        }
        else {
            Add-Warning "Lenovo-model '$model' is niet als zakelijk of consumententoestel herkend; Vantage-installatie overgeslagen."
        }
        Install-WingetPackage 'Lenovo.SystemUpdate' 'Lenovo System Update' | Out-Null
    }
    elseif ($manufacturer -match '(?i)Dell') {
        Install-WingetPackage 'Dell.CommandUpdate' 'Dell Command | Update' | Out-Null
    }
    else {
        Add-Action 'Vendor-tools overgeslagen' @(
            "Geen ondersteunde fabrikant herkend ('$manufacturer')."
        )
    }
}

function Get-InstalledApplication {
    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($path in $paths) {
        Get-ItemProperty -Path $path -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName } |
            Select-Object -ExpandProperty DisplayName
    }
}

function Get-MonitorList {
    $monitors = @(Get-CimInstance -Namespace 'root\wmi' -ClassName WmiMonitorID `
        -ErrorAction SilentlyContinue | Where-Object { $_.Active })

    foreach ($monitor in $monitors) {
        $manufacturer = (-join @($monitor.ManufacturerName |
            Where-Object { $_ -ne 0 } | ForEach-Object { [char]$_ })).Trim()
        $model = (-join @($monitor.UserFriendlyName |
            Where-Object { $_ -ne 0 } | ForEach-Object { [char]$_ })).Trim()
        $serial = (-join @($monitor.SerialNumberID |
            Where-Object { $_ -ne 0 } | ForEach-Object { [char]$_ })).Trim()

        [pscustomobject]@{
            Manufacturer = $manufacturer
            Model        = $model
            Serial       = $serial
        }
    }
}

function Get-HardwareInventory {
    $system = Get-CimInstance Win32_ComputerSystem
    $bios = Get-CimInstance Win32_BIOS
    $os = Get-CimInstance Win32_OperatingSystem
    $processor = Get-CimInstance Win32_Processor | Select-Object -First 1
    $video = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue)
    $memory = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction SilentlyContinue)
    $memoryArray = Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction SilentlyContinue |
        Select-Object -First 1
    $disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' `
        -ErrorAction SilentlyContinue)
    $adapters = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)
    $cameras = @(Get-PnpDevice -Class Camera, Image -Status OK -ErrorAction SilentlyContinue)
    $audio = @(Get-PnpDevice -Class AudioEndpoint -Status OK -ErrorAction SilentlyContinue)
    $monitors = @(Get-MonitorList)

    $ramGB = [math]::Round((($memory | Measure-Object Capacity -Sum).Sum / 1GB), 0)
    $slotCount = if ($memoryArray) { [int]$memoryArray.MemoryDevices } else { $memory.Count }
    $freeSlots = [math]::Max(0, $slotCount - $memory.Count)

    $displayVersion = ''
    try {
        $displayVersion = (Get-ItemProperty `
            'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' `
            -ErrorAction Stop).DisplayVersion
    }
    catch { }
    $build = "$($os.BuildNumber)$(if ($displayVersion) { " ($displayVersion)" })"

    $domain = if ($system.PartOfDomain) {
        "Domein: $($system.Domain)"
    }
    else {
        "Werkgroep: $($system.Workgroup)"
    }

    $entra = 'Status niet beschikbaar'
    $dsregPath = Join-Path $env:SystemRoot 'System32\dsregcmd.exe'
    if (Test-Path $dsregPath) {
        $dsregOutput = & $dsregPath /status 2>$null
        $azureLine = $dsregOutput |
            Where-Object { $_ -match '^\s*AzureAdJoined\s*:' } |
            Select-Object -First 1
        if ($azureLine) { $entra = $azureLine.Trim() }
    }

    $bitlocker = 'Status niet beschikbaar'
    try {
        $volume = Get-BitLockerVolume -MountPoint 'C:' -ErrorAction Stop
        $bitlocker = "$($volume.ProtectionStatus) / $($volume.VolumeStatus)"
    }
    catch {
        $manageBde = Join-Path $env:SystemRoot 'System32\manage-bde.exe'
        if (Test-Path $manageBde) {
            $lines = & $manageBde -status C: 2>$null |
                Where-Object { $_ -match 'Protection Status|Conversion Status' }
            if ($lines) { $bitlocker = ($lines -join '; ').Trim() }
        }
    }

    $tpmStatus = 'Niet beschikbaar'
    try {
        $tpm = Get-Tpm -ErrorAction Stop
        $tpmStatus = "Aanwezig=$($tpm.TpmPresent), klaar=$($tpm.TpmReady), versie=$($tpm.ManufacturerVersion)"
    }
    catch { }

    $batteryStatus = 'Niet van toepassing'
    if ($script:FormFactor -eq 'Laptop/Tablet') {
        $battery = Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($battery) {
            $batteryStatus = "Lading $($battery.EstimatedChargeRemaining)%; batterijgezondheid niet beschikbaar via standaard-WMI"
        }
        else {
            $batteryStatus = 'Batterij niet gedetecteerd'
        }
    }

    $apps = @(Get-InstalledApplication)
    $office = @($apps | Where-Object { $_ -match 'Microsoft 365|Microsoft Office|Office 16' })
    $dattoApps = @($apps | Where-Object { $_ -match 'Datto|CentraStage|Autotask Endpoint' })
    $trendApps = @($apps | Where-Object { $_ -match 'Trend Micro|Worry-Free|Security Agent|Apex One' })
    $services = @(Get-Service -ErrorAction SilentlyContinue)
    $dattoServices = @($services | Where-Object {
        $_.Name -match 'Datto|CentraStage|CagService' -or
        $_.DisplayName -match 'Datto|CentraStage'
    })
    $trendServices = @($services | Where-Object {
        $_.Name -match 'TMBMServer|NTRTScan|TmCCSF' -or
        $_.DisplayName -match 'Trend Micro|Worry-Free'
    })

    $fastStartup = (Get-ItemProperty `
        'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' `
        -ErrorAction SilentlyContinue).HiberbootEnabled
    $rebootPending = Test-SystemRebootPending

    $language = 'Niet beschikbaar'
    try {
        $language = (Get-WinUserLanguageList | ForEach-Object {
            "$($_.Language):$($_.InputMethodTips -join ',')"
        }) -join '; '
    }
    catch { }

    $network = @($adapters | ForEach-Object { "$($_.Name): $($_.Status)" })
    $microphones = @($audio | Where-Object {
        $_.FriendlyName -match 'Mic|Microfoon'
    } | ForEach-Object { $_.FriendlyName })
    $audioOutputs = @($audio | Where-Object {
        $_.FriendlyName -notmatch 'Mic|Microfoon'
    } | ForEach-Object { $_.FriendlyName })
    $diskDetails = @($disks | ForEach-Object {
        "$($_.DeviceID) $([math]::Round($_.FreeSpace / 1GB, 1)) GB vrij / $([math]::Round($_.Size / 1GB, 1)) GB"
    })

    return [pscustomobject]@{
        Manufacturer = $system.Manufacturer
        Model        = $system.Model
        ProductNumber = $system.SystemSKUNumber
        SerialNumber = $bios.SerialNumber
        CPU          = if ($processor) { $processor.Name.Trim() } else { 'Niet beschikbaar' }
        GPU          = (@($video | ForEach-Object { $_.Name } | Select-Object -Unique) -join ', ')
        RAM          = "$ramGB GB; $($memory.Count) bezette / $freeSlots vrije slots"
        Disks        = $diskDetails
        OS           = "$($os.Caption), versie $build"
        Hostname     = $env:COMPUTERNAME
        Monitors     = $monitors
        Network      = $network
        Cameras      = @($cameras | ForEach-Object { $_.FriendlyName })
        Microphones  = $microphones
        Audio        = $audioOutputs
        Battery      = $batteryStatus
        Domain       = $domain
        Entra        = $entra
        BitLocker    = $bitlocker
        TPM          = $tpmStatus
        DattoApps    = $dattoApps
        DattoServices = $dattoServices
        TrendApps    = $trendApps
        TrendServices = $trendServices
        Office       = $office
        FastStartupOff = ($fastStartup -eq 0)
        RebootPending = ($script:NeedReboot -or $rebootPending)
        Language     = $language
    }
}

function Get-ServiceCheck {
    param($InstalledApps, $ServiceList, [string]$AppPattern)

    $installed = @($InstalledApps | Where-Object { $_ -match $AppPattern }).Count -gt 0
    $active = @($ServiceList | Where-Object { $_.Status -eq 'Running' }).Count -gt 0

    if ($installed -and $active) { return 'OK' }
    if ($installed -or $ServiceList.Count -gt 0) { return 'ACTIE NODIG' }
    return 'Niet gevonden'
}

function Format-TicketBlock {
    param([string]$Title, [object[]]$Items)

    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add($Title)
    foreach ($item in $Items) {
        $lines.Add("- $($item.Title)")
        foreach ($detail in $item.Details) {
            $lines.Add("    > $detail")
        }
    }
    return ($lines -join "`r`n")
}

function New-TicketOutput {
    param($Inventory)

    $customerItems = New-Object 'System.Collections.Generic.List[object]'
    $customerItems.Add([pscustomobject]@{
        Title = 'Klantgegevens geregistreerd'
        Details = @(
            "Klant: $script:CustomerName."
        )
    })

    foreach ($action in $script:Actions) {
        if ($action.Title -match 'account|wachtwoord|BitLocker|TPM|Datto|Trend|domein|Entra|Snel opstarten|herstart|taal|toetsenbord|VPN|audit|bloatware|beleid') {
            continue
        }
        $customerItems.Add($action)
    }

    if ($Inventory.Monitors.Count -gt 0) {
        $screens = ($Inventory.Monitors | ForEach-Object {
            "$($_.Manufacturer) $($_.Model), SN $($_.Serial)"
        }) -join '; '
    }
    else {
        $screens = 'Geen EDID-schermen gedetecteerd'
    }

    $diskText = if ($Inventory.Disks.Count) {
        $Inventory.Disks -join '; '
    }
    else {
        'Geen lokale schijven gedetecteerd'
    }

    $customerItems.Add([pscustomobject]@{
        Title = 'Hardware-inventaris opgenomen'
        Details = @(
            "Model: $($Inventory.Manufacturer) $($Inventory.Model); productnummer: $($Inventory.ProductNumber); serienummer: $($Inventory.SerialNumber).",
            "CPU: $($Inventory.CPU); GPU: $($Inventory.GPU); RAM: $($Inventory.RAM).",
            "Schijven: $diskText.",
            "Windows: $($Inventory.OS); huidige toestelnaam: $($Inventory.Hostname).",
            "Schermen: $screens."
        )
    })

    $networkText = if ($Inventory.Network.Count) { $Inventory.Network -join '; ' } else { 'Geen fysieke adapters gedetecteerd' }
    $cameraText = if ($Inventory.Cameras.Count) { $Inventory.Cameras -join ', ' } else { 'Geen actieve webcam gedetecteerd' }
    $micText = if ($Inventory.Microphones.Count) { $Inventory.Microphones -join ', ' } else { 'Geen actieve microfoon gedetecteerd' }
    $audioText = if ($Inventory.Audio.Count) { $Inventory.Audio -join ', ' } else { 'Geen actief audio-uitvoerapparaat gedetecteerd' }

    $customerItems.Add([pscustomobject]@{
        Title = 'Randapparatuur en netwerk gecontroleerd'
        Details = @(
            "Netwerkadapters: $networkText.",
            "Webcams: $cameraText.",
            "Microfoons: $micText.",
            "Audio-uitvoer: $audioText.",
            "Batterij: $($Inventory.Battery)."
        )
    })

    if ($script:UpdateNote) {
        $customerItems.Add([pscustomobject]@{
            Title = 'Windows Updates gecontroleerd'
            Details = @($script:UpdateNote)
        })
    }

    $customerBlock = Format-TicketBlock `
        "[WERKINGSKLAAR MAKEN $script:ComputerName]" `
        $customerItems.ToArray()

    $internalItems = New-Object 'System.Collections.Generic.List[object]'
    $credentialDetails = @($script:Credentials | ForEach-Object {
        "$($_.User) -> account ingesteld; wachtwoord niet opgenomen in dit rapport."
    })
    if ($credentialDetails.Count -eq 0) {
        $credentialDetails = @('Geen lokale accounts aangemaakt.')
    }

    $internalItems.Add([pscustomobject]@{
        Title = 'Lokale accounts'
        Details = $credentialDetails
    })
    $internalItems.Add([pscustomobject]@{
        Title = 'Aansluiting en beveiligingsstatus gecontroleerd'
        Details = @(
            "Domein/werkgroep: $($Inventory.Domain); Entra ID: $($Inventory.Entra).",
            "Datto RMM: $(Get-ServiceCheck $Inventory.DattoApps $Inventory.DattoServices 'Datto|CentraStage|Autotask Endpoint').",
            "Trend Micro Worry-Free: $(Get-ServiceCheck $Inventory.TrendApps $Inventory.TrendServices 'Trend Micro|Worry-Free|Security Agent|Apex One').",
            "BitLocker C:: $($Inventory.BitLocker); TPM 2.0: $($Inventory.TPM).",
            "Microsoft 365/Office geïnstalleerd: $(if ($Inventory.Office.Count) { 'ja' } else { 'nee' }).",
            "Snel opstarten uitgeschakeld: $(if ($Inventory.FastStartupOff) { 'ja' } else { 'nee' }).",
            "Herstart vereist: $(if ($Inventory.RebootPending) { 'ja' } else { 'nee' }).",
            "Windows-taal/invoermethode: $($Inventory.Language)."
        )
    })

    foreach ($warning in $script:Warnings) {
        $internalItems.Add([pscustomobject]@{
            Title = 'Technisch aandachtspunt'
            Details = @($warning)
        })
    }

    $internalBlock = Format-TicketBlock `
        "[TECHNISCHE NOTITIE $script:ComputerName]" `
        $internalItems.ToArray()

    return [pscustomobject]@{
        Customer = $customerBlock
        Internal = $internalBlock
    }
}

function Invoke-ConfiguredBaseline {
    if ($SkipBaseline) {
        Add-Action 'Systeem-baseline overgeslagen' @('De -SkipBaseline-optie is actief.')
        Write-Status 'Systeem-baseline overgeslagen op verzoek.' 'INFO'
        return
    }
    Set-SystemBaseline
}

function Invoke-ConfiguredUpdates {
    if ($SkipWindowsUpdates) {
        Add-Action 'Windows Updates overgeslagen' @('De -SkipWindowsUpdates-optie is actief.')
        Write-Status 'Windows Updates overgeslagen op verzoek.' 'INFO'
    }
    else {
        Invoke-WindowsUpdates
    }

    if ($SkipVendorUpdateScans) {
        Add-Action 'Fabrikantupdatescan overgeslagen' @('De -SkipVendorUpdateScans-optie is actief.')
        Write-Status 'Fabrikantupdatescan overgeslagen op verzoek.' 'INFO'
    }
    else {
        Start-VendorUpdateTools
    }
}

function Invoke-Deployment {
    if (-not $script:IsAuditOnly) {
        Invoke-ConfiguredBaseline

        if ($script:SelectedModules -contains '1') {
            if (Test-LocalEndUserAccount) {
                Add-Action 'Per-gebruiker-apps uitgesteld' @(
                    'Installatie start bij de eerstvolgende aanmelding van het klantaccount.'
                )
            }
            else {
                Install-BasicSoftware
            }
        }
        if ($script:SelectedModules -contains '2') {
            if (Test-LocalEndUserAccount) {
                Add-Action 'Microsoft 365-installatie uitgesteld' @(
                    'Installatie start bij de eerstvolgende aanmelding van het klantaccount.'
                )
            }
            else {
                Install-Office365
            }
        }
        if ($script:SelectedModules -contains '3') { Install-EidSoftware }
        if ($script:SelectedModules -contains '4') {
            Invoke-DeployStep 'Geselecteerde bloatware verwijderen' {
                Remove-CuratedBloatware
            } | Out-Null
        }
        if ($script:SelectedModules -contains '5') { Invoke-VpnPreparation }

        Invoke-ConfiguredUpdates

        if (Test-LocalEndUserAccount) {
            Invoke-DeployStep 'Klantfase na aanmelding inplannen' {
                Register-UserPhaseTask
                return $true
            } | Out-Null
        }
    }
    else {
        Add-Action 'Alleen audit uitgevoerd' @(
            'Er zijn geen installaties of configuratiewijzigingen gestart.'
        )
        $script:UpdateNote = 'Windows Updates niet gestart in audit-only modus.'
    }

    return Get-HardwareInventory
}

function Write-TicketOutput {
    param($Blocks)

    $combined = $Blocks.Customer + "`r`n`r`n" + $Blocks.Internal

    Write-SectionHeader 'TICKETRAPPORT'
    Write-Host '  KLANTBLOK' -ForegroundColor Cyan
    Write-Host $Blocks.Customer
    Write-Host ''
    Write-Host '  TECHNISCHE NOTITIE' -ForegroundColor Yellow
    Write-Host $Blocks.Internal

    try {
        New-Item -Path (Split-Path -Parent $script:OutputFile) `
            -ItemType Directory -Force -ErrorAction Stop | Out-Null
        Set-Content -LiteralPath $script:OutputFile -Value $combined `
            -Encoding UTF8 -ErrorAction Stop
        Write-Status "Ticketblokken opgeslagen in $script:OutputFile" 'OK'
    }
    catch {
        Add-Warning "Ticketbestand kon niet worden opgeslagen: $($_.Exception.Message)"
    }

    if (Read-YesNo 'Beide blokken naar het klembord kopiëren?' $false) {
        try {
            Set-Clipboard -Value $combined -ErrorAction Stop
            Write-Status 'Beide blokken naar het klembord gekopieerd.' 'OK'
        }
        catch {
            Add-Warning "Klembord niet bijgewerkt: $($_.Exception.Message)"
        }
    }

    if (Read-YesNo 'Alleen C:\Temp\Lipa-Ticket-Output.txt opruimen?' $false) {
        try {
            Remove-Item -LiteralPath $script:OutputFile -Force -ErrorAction Stop
            Write-Status 'Ticketbestand verwijderd.' 'OK'
        }
        catch {
            Add-Warning "Ticketbestand kon niet verwijderd worden: $($_.Exception.Message)"
        }
    }
}


function Invoke-HandoverCheck {
    $handoverPath = $null
    $temporaryPath = $null
    $previousProtocol = $null

    try {
        if ($PSScriptRoot) {
            $candidatePath = Join-Path $PSScriptRoot 'Lipa-Handover-Check.ps1'
            if (Test-Path -LiteralPath $candidatePath -PathType Leaf) {
                $handoverPath = $candidatePath
            }
        }

        if (-not $handoverPath) {
            $temporaryPath = Join-Path $env:TEMP ("Lipa-Handover-Check-{0}.ps1" -f [guid]::NewGuid().ToString('N'))
            $previousProtocol = [Net.ServicePointManager]::SecurityProtocol
            try {
                [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
                Invoke-WebRequest -Uri 'https://raw.githubusercontent.com/LoreGrymonprezPXL/Lipa-Automation-Tools/refs/heads/main/checks/Lipa-Handover-Check.ps1' -OutFile $temporaryPath -UseBasicParsing -ErrorAction Stop
            }
            finally {
                [Net.ServicePointManager]::SecurityProtocol = $previousProtocol
            }

            if (-not (Test-Path -LiteralPath $temporaryPath -PathType Leaf)) {
                throw 'De Handover Check kon niet naar een tijdelijk bestand worden gedownload.'
            }
            $handoverPath = $temporaryPath
        }

        $handoverScript = Get-Content -LiteralPath $handoverPath -Raw -ErrorAction Stop
        $handoverBlock = [scriptblock]::Create($handoverScript)
        $handoverParameters = @{}
        if (-not [string]::IsNullOrWhiteSpace($script:CustomerName)) {
            $handoverParameters.CustomerName = $script:CustomerName
        }
        if (-not [string]::IsNullOrWhiteSpace($script:TicketNumber)) {
            $handoverParameters.TicketNr = $script:TicketNumber
        }
        if (-not [string]::IsNullOrWhiteSpace($script:EndUser)) {
            $handoverParameters.CustomerUser = $script:EndUser
        }
        if (-not [string]::IsNullOrWhiteSpace($script:ComputerName)) {
            $handoverParameters.ExpectedHostname = $script:ComputerName
        }
        & $handoverBlock @handoverParameters
    }
    finally {
        if ($temporaryPath -and (Test-Path -LiteralPath $temporaryPath)) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Stop
        }
    }
}

function Show-DeployDashboard {
    Clear-Host
    Write-SectionHeader 'LIPA ICT  /  WINDOWS DEPLOYMENT'
    Write-Host '  Werkplek klaarzetten en controleren' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  UITVOEREN' -ForegroundColor DarkGray
    Write-MenuOption '1' 'Volledige configuratie  |  baseline, modules en updates'
    Write-MenuOption '2' 'Geselecteerde softwaremodules'
    Write-MenuOption '3' 'Systeem-baseline'
    Write-MenuOption '4' 'Windows- en fabrikantupdates'
    Write-MenuOption '5' 'Controle en ticketrapport'
    Write-MenuOption '6' 'Handover Check  |  controle en gericht herstel'
    Write-MenuOption '7' 'Ticketrapport van de huidige toestand'
    Write-MenuOption 'Q' 'Stoppen'
    $skipOptions = @()
    if ($SkipBaseline) { $skipOptions += 'baseline' }
    if ($SkipWindowsUpdates) { $skipOptions += 'Windows Updates' }
    if ($SkipVendorUpdateScans) { $skipOptions += 'fabrikantupdatescan' }
    if ($skipOptions.Count -gt 0) {
        Write-Host "  Overgeslagen: $($skipOptions -join ', ')" -ForegroundColor Yellow
    }
    if ($SkipIntake) {
        Write-Host '  Intake overgeslagen: huidige toestelnaam behouden; geen lokaal account of modules tenzij expliciet gekozen.' -ForegroundColor Yellow
    }
    Write-Host '  Klantprofiel-fase start bij de eerstvolgende aanmelding van de lokale klantgebruiker.' -ForegroundColor DarkGray
    Write-Host ''
}

function Confirm-DeployChanges {
    param([string]$ActionName)

    if (-not $script:IsAuditOnly) { return $true }
    return (Read-YesNo "Audit-only was geselecteerd. Toch '$ActionName' uitvoeren?" $false)
}

function Invoke-DashboardAction {
    param([string]$Choice)

    switch ($Choice) {
        '1' {
            if ($script:IsAuditOnly) {
                Write-Status 'Audit-only actief: er worden geen configuratiewijzigingen of installaties uitgevoerd.' 'INFO'
            }
            $inventory = Invoke-Deployment
            $blocks = New-TicketOutput $inventory
            Write-TicketOutput $blocks
        }
        '2' {
            $softwareModules = @($script:SelectedModules | Where-Object { $_ -in @('1', '2', '3', '4', '5') })
            if ($softwareModules.Count -eq 0) {
                Write-Status 'Geen softwaremodules geselecteerd. Kies bij de intake een of meer modules 1 tot en met 5.' 'WARN'
                return
            }
            if (-not (Confirm-DeployChanges 'de geselecteerde softwaremodules')) { return }

            if ($softwareModules -contains '1') {
                if (Test-LocalEndUserAccount) {
                    Add-Action 'Per-gebruiker-apps uitgesteld' @(
                        'Installatie start bij de eerstvolgende aanmelding van het klantaccount.'
                    )
                }
                else {
                    Install-BasicSoftware
                }
            }
            if ($softwareModules -contains '2') {
                if (Test-LocalEndUserAccount) {
                    Add-Action 'Microsoft 365-installatie uitgesteld' @(
                        'Installatie start bij de eerstvolgende aanmelding van het klantaccount.'
                    )
                }
                else {
                    Install-Office365
                }
            }
            if ($softwareModules -contains '3') { Install-EidSoftware }
            if ($softwareModules -contains '4') {
                Invoke-DeployStep 'Geselecteerde bloatware verwijderen' {
                    Remove-CuratedBloatware
                } | Out-Null
            }
            if ($softwareModules -contains '5') { Invoke-VpnPreparation }
            if (Test-LocalEndUserAccount) {
                Invoke-DeployStep 'Klantfase na aanmelding inplannen' {
                    Register-UserPhaseTask
                    return $true
                } | Out-Null
            }
            [void](Get-HardwareInventory)
        }
        '3' {
            if (-not (Confirm-DeployChanges 'de systeem-baseline')) { return }
            Invoke-ConfiguredBaseline
            [void](Get-HardwareInventory)
        }
        '4' {
            if (-not (Confirm-DeployChanges 'Windows- en fabrikantupdates')) { return }
            Invoke-ConfiguredUpdates
            [void](Get-HardwareInventory)
        }
        '5' {
            $previousAuditOnly = $script:IsAuditOnly
            $previousModules = $script:SelectedModules
            try {
                $script:IsAuditOnly = $true
                $script:SelectedModules = @()
                $inventory = Invoke-Deployment
                $blocks = New-TicketOutput $inventory
                Write-TicketOutput $blocks
            }
            finally {
                $script:IsAuditOnly = $previousAuditOnly
                $script:SelectedModules = $previousModules
            }
        }
        '6' {
            Invoke-HandoverCheck
        }
        '7' {
            $inventory = Get-HardwareInventory
            Add-Action 'Inventarisatie uitgevoerd' @('Huidige hardware- en softwaretoestand opgenomen in het ticketrapport.')
            $blocks = New-TicketOutput $inventory
            Write-TicketOutput $blocks
        }
        default {
            Write-Status "Onbekende keuze '$Choice'. Kies 1 tot en met 7 of Q." 'WARN'
        }
    }
}

try {
    if ($UserPhase) {
        Initialize-JsonConfig
        Set-UserProfileConfiguration
        Write-Status 'Klantprofiel-fase voltooid.' 'OK'
        exit
    }

    if (-not (Test-Administrator)) {
        Write-Status 'Administratorrechten zijn vereist; er wordt om elevation gevraagd.' 'WARN'
        if (Start-ElevatedCopy) { exit }
    }

    Initialize-JsonConfig
    $intakeReady = $false

    while ($true) {
        Show-DeployDashboard
        $choice = (Read-Host 'Keuze (1-7, Q = stoppen)').Trim().ToUpperInvariant()
        if ($choice -eq 'Q') { break }
        if (-not $choice) { continue }
        if ($choice -notin @('1', '2', '3', '4', '5', '6', '7')) {
            Write-Status "Onbekende keuze '$choice'. Kies 1 tot en met 7 of Q." 'WARN'
            [void](Read-Host 'Druk op Enter om terug te keren naar het dashboard')
            continue
        }

        try {
            if ($choice -eq '6') {
                Invoke-HandoverCheck
            }
            else {
                if (-not $intakeReady) {
                    $profile = Get-DeviceProfile
                    Write-Host "  Detectie: $($profile.OS.Caption), editie $script:Edition, toesteltype $script:FormFactor"
                    if ($script:Config.WindowsEdition -and
                        ([string]$script:Config.WindowsEdition -notmatch [regex]::Escape($script:Edition))) {
                        Add-Warning "WindowsEdition is een gewenste configuratiewaarde; dit script wijzigt de Windows-editie niet (huidig: $script:Edition)."
                    }
                    Read-Intake $profile
                    $intakeReady = $true
                    if ($script:IsAuditOnly) {
                        Write-Status 'Audit-only geselecteerd. Configuratiewijzigingen vragen afzonderlijke bevestiging.' 'INFO'
                    }
                }
                Invoke-DashboardAction $choice
            }
        }
        catch {
            Write-Status "Actie '$choice' mislukt: $($_.Exception.Message)" 'FAIL'
            Write-Host 'De dashboard-sessie blijft open; controleer de fout voordat je verdergaat.' -ForegroundColor Yellow
        }

        [void](Read-Host 'Druk op Enter om terug te keren naar het dashboard')
    }

    Write-Host ''
    Write-Status 'Dashboard afgesloten.' 'OK'
    if ($script:NeedReboot) {
        Write-Status 'Een herstart is vereist om wijzigingen volledig toe te passen.' 'WARN'
    }
}
catch {
    Write-Status "Fatale fout: $($_.Exception.Message)" 'FAIL'
    Write-Host 'Controleer de foutmelding; het resultaat is niet als volledig gevalideerd gemarkeerd.' -ForegroundColor Yellow
}
