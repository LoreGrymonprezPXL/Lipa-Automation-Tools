Set-StrictMode -Version 2.0

function New-LipaRunContext {
    [CmdletBinding()]
    param([hashtable]$Metadata = @{})

    [pscustomobject]@{
        RunId       = [guid]::NewGuid().ToString('N')
        StartedAt   = [DateTime]::UtcNow
        Metadata    = $Metadata
        Results     = New-Object 'System.Collections.Generic.List[object]'
        Actions     = New-Object 'System.Collections.Generic.List[object]'
        Checks      = New-Object 'System.Collections.Generic.List[object]'
        Warnings    = New-Object 'System.Collections.Generic.List[string]'
        CompletedSteps = @{}
    }
}

function Set-LipaTypedResult {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()]
        [System.Collections.Generic.List[object]]$Collection,
        [Parameter(Mandatory)][psobject]$Result
    )

    for ($index = 0; $index -lt $Collection.Count; $index++) {
        if ($Collection[$index].Id -eq $Result.Id) {
            $Collection[$index] = $Result
            return
        }
    }
    $Collection.Add($Result)
}

function Add-LipaResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Context,
        [Parameter(Mandatory)][ValidateSet('Action', 'Check', 'Warning')][string]$Kind,
        [string]$Id,
        [string]$Section = '',
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Status,
        [string]$Detail = '',
        [string]$Fix = '',
        [ValidateSet('Customer', 'Internal', 'Both')][string]$Visibility = 'Both'
    )

    if (-not $Id) {
        $Id = '{0}|{1}|{2}' -f $Kind, $Section, $Name
    }

    $result = [pscustomobject]@{
        Id         = $Id
        Kind       = $Kind
        Section    = $Section
        Item       = $Name
        Name       = $Name
        Title      = $Name
        Status     = $Status
        Detail     = $Detail
        Details    = @($Detail -split "`r?`n" | Where-Object { $_ })
        Fix        = $Fix
        Visibility = $Visibility
        UpdatedAt  = [DateTime]::UtcNow
    }

    Set-LipaTypedResult -Collection $Context.Results -Result $result
    if ($Kind -eq 'Action') {
        Set-LipaTypedResult -Collection $Context.Actions -Result $result
    }
    elseif ($Kind -eq 'Check') {
        Set-LipaTypedResult -Collection $Context.Checks -Result $result
    }
    elseif ($Detail -and -not $Context.Warnings.Contains($Detail)) {
        $Context.Warnings.Add($Detail)
    }

    return $result
}

function Add-LipaAction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Context,
        [Parameter(Mandatory)][string]$Name,
        [string]$Id,
        [string]$Detail = '',
        [string]$Status = 'Succeeded',
        [ValidateSet('Customer', 'Internal', 'Both')][string]$Visibility = 'Both'
    )

    Add-LipaResult -Context $Context -Kind Action -Id $Id -Name $Name `
        -Status $Status -Detail $Detail -Visibility $Visibility
}

function Add-LipaCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Context,
        [Parameter(Mandatory)][string]$Section,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('OK', 'WARN', 'FAIL', 'INFO')][string]$Status,
        [string]$Detail = '',
        [string]$Fix = '',
        [string]$Id
    )

    Add-LipaResult -Context $Context -Kind Check -Id $Id -Section $Section `
        -Name $Name -Status $Status -Detail $Detail -Fix $Fix
}

function Add-LipaWarning {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Context,
        [Parameter(Mandatory)][string]$Name,
        [string]$Id,
        [string]$Section = 'Uitvoering',
        [Parameter(Mandatory)][string]$Detail
    )

    Add-LipaResult -Context $Context -Kind Warning -Id $Id -Section $Section `
        -Name $Name -Status WARN -Detail $Detail -Visibility Internal
}

function Get-LipaCollectionItems {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Collection,
        [string]$CollectionName = 'collection'
    )

    if ($null -eq $Collection) { return @() }
    try {
        $countValue = $Collection.Count
        if ($null -eq $countValue) { throw 'Count is null.' }
        $count = [int]$countValue
    }
    catch {
        throw "De $CollectionName heeft geen geldige Count-eigenschap: $($_.Exception.Message)"
    }
    if ($count -lt 0) { throw "De $CollectionName gaf een ongeldige Count terug: $count." }

    $items = New-Object 'System.Collections.Generic.List[object]'
    for ($index = 0; $index -lt $count; $index++) {
        try {
            $currentCountValue = $Collection.Count
            if ($null -eq $currentCountValue) { throw 'Count is null.' }
            $currentCount = [int]$currentCountValue
        }
        catch {
            throw "De $CollectionName kon niet opnieuw worden geteld: $($_.Exception.Message)"
        }
        if ($index -ge $currentCount) { break }

        try {
            $item = $Collection.Item([int]$index)
        }
        catch {
            try {
                $currentCountValue = $Collection.Count
                if ($null -eq $currentCountValue) { throw 'Count is null.' }
                $currentCount = [int]$currentCountValue
            }
            catch { throw "Index $index van $CollectionName kon niet worden gelezen: $($_.Exception.Message)" }
            if ($index -ge $currentCount) { break }
            throw "Index $index van $CollectionName kon niet worden gelezen: $($_.Exception.Message)"
        }
        if ($null -eq $item) {
            throw "Index $index van $CollectionName leverde geen item op."
        }
        $items.Add($item)
    }

    return $items.ToArray()
}

function Find-LipaDesktopFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$DesktopPaths,
        [Parameter(Mandatory)][string]$FileName
    )

    if ([string]::IsNullOrWhiteSpace($FileName) -or
        [IO.Path]::GetFileName($FileName) -ne $FileName) {
        throw "Ongeldige desktop-bestandsnaam: '$FileName'."
    }

    foreach ($desktopPath in $DesktopPaths) {
        if ([string]::IsNullOrWhiteSpace($desktopPath)) { continue }
        $candidate = Join-Path $desktopPath $FileName
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return Get-Item -LiteralPath $candidate -ErrorAction Stop
        }
    }
    return $null
}

function Invoke-LipaStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Context,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Operation,
        [scriptblock]$Test,
        [switch]$Force,
        [switch]$Quiet
    )

    if (-not $Force -and $Context.CompletedSteps.ContainsKey($Id)) {
        return $Context.CompletedSteps[$Id]
    }

    if ($Test -and (& $Test)) {
        $detail = 'De gewenste toestand is al aanwezig.'
        if (-not $Quiet) {
            Add-LipaAction -Context $Context -Id $Id -Name $Name `
                -Status 'Skipped' -Detail $detail | Out-Null
        }
        $stepResult = [pscustomobject]@{
            Id = $Id
            Name = $Name
            Status = 'Skipped'
            Detail = $detail
            Output = $null
        }
        $Context.CompletedSteps[$Id] = $stepResult
        return $stepResult
    }

    try {
        $operationResult = & $Operation
        if ($operationResult -is [bool] -and -not $operationResult) {
            throw "Stap '$Name' gaf false terug."
        }

        $detail = if ($operationResult -is [string]) { $operationResult } else { '' }
        if (-not $Quiet) {
            Add-LipaAction -Context $Context -Id $Id -Name $Name `
                -Status 'Succeeded' -Detail $detail | Out-Null
        }
        $stepResult = [pscustomobject]@{
            Id = $Id
            Name = $Name
            Status = 'Succeeded'
            Detail = $detail
            Output = $operationResult
        }
        $Context.CompletedSteps[$Id] = $stepResult
        return $stepResult
    }
    catch {
        if (-not $Quiet) {
            Add-LipaAction -Context $Context -Id $Id -Name $Name `
                -Status 'Failed' -Detail $_.Exception.Message -Visibility Internal | Out-Null
        }
        $Context.CompletedSteps.Remove($Id)
        throw
    }
}

function Get-LipaReportModel {
    [CmdletBinding()]
    param([Parameter(Mandatory)][psobject]$Context)

    $results = @($Context.Results | Sort-Object UpdatedAt)
    $checks = @($results | Where-Object Kind -eq 'Check')
    $actions = @($results | Where-Object Kind -eq 'Action')
    $failedActions = @($actions | Where-Object Status -eq 'Failed')
    $warnings = @($results | Where-Object { $_.Kind -eq 'Warning' -or $_.Status -eq 'WARN' })
    $counts = @{
        OK   = @($checks | Where-Object Status -eq 'OK').Count
        WARN = @($checks | Where-Object Status -eq 'WARN').Count
        FAIL = @($checks | Where-Object Status -eq 'FAIL').Count
        INFO = @($checks | Where-Object Status -eq 'INFO').Count
    }
    $outcome = if ($counts.FAIL -gt 0 -or $failedActions.Count -gt 0) {
        'FAIL'
    }
    elseif ($counts.WARN -gt 0 -or $warnings.Count -gt 0) {
        'WARN'
    }
    else {
        'OK'
    }

    [pscustomobject]@{
        SchemaVersion = 1
        RunId         = $Context.RunId
        StartedAt     = $Context.StartedAt
        GeneratedAt   = [DateTime]::UtcNow
        Metadata      = $Context.Metadata
        Outcome       = $outcome
        Counts        = $counts
        Actions       = $actions
        Checks        = $checks
        Warnings      = $warnings
        Results       = $results
    }
}

function ConvertTo-LipaTextReport {
    [CmdletBinding()]
    param([Parameter(Mandatory)][psobject]$Model)

    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add('LIPA ENDPOINT-RAPPORT')
    $lines.Add("Run: $($Model.RunId)")
    $lines.Add("Resultaat: $($Model.Outcome)")
    foreach ($entry in $Model.Metadata.GetEnumerator()) {
        $lines.Add(('{0}: {1}' -f $entry.Key, $entry.Value))
    }
    $lines.Add('')

    foreach ($result in $Model.Results) {
        $label = if ($result.Section) { "$($result.Section) / $($result.Name)" } else { $result.Name }
        $lines.Add("[$($result.Kind):$($result.Status)] $label")
        if ($result.Detail) {
            foreach ($detailLine in ($result.Detail -split "`r?`n")) {
                if ($detailLine) { $lines.Add("  $detailLine") }
            }
        }
        if ($result.Fix) { $lines.Add("  Herstel: $($result.Fix)") }
    }

    return ($lines -join "`r`n")
}

function ConvertTo-LipaHtmlReport {
    [CmdletBinding()]
    param([Parameter(Mandatory)][psobject]$Model)

    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add('<!doctype html><html lang="nl"><head><meta charset="utf-8">')
    $lines.Add('<meta name="viewport" content="width=device-width, initial-scale=1">')
    $lines.Add('<title>Lipa endpoint-rapport</title>')
    $lines.Add('<style>body{font:14px Segoe UI,Arial;margin:2rem;color:#202936}table{border-collapse:collapse;width:100%}th,td{border:1px solid #ccd3dc;padding:.5rem;text-align:left;vertical-align:top}th{background:#edf1f5}.FAIL{background:#f9d6d9}.WARN{background:#fff1c9}.OK{background:#dff3e4}.INFO{background:#eef2f7}pre{white-space:pre-wrap;margin:0}</style></head><body>')
    $lines.Add("<h1>Lipa endpoint-rapport</h1><p>Resultaat: $([System.Net.WebUtility]::HtmlEncode([string]$Model.Outcome))</p>")
    $lines.Add('<table><thead><tr><th>Type</th><th>Status</th><th>Onderdeel</th><th>Details</th></tr></thead><tbody>')
    foreach ($result in $Model.Results) {
        $name = if ($result.Section) { "$($result.Section) / $($result.Name)" } else { $result.Name }
        $lines.Add(("<tr class='{0}'><td>{1}</td><td>{2}</td><td>{3}</td><td><pre>{4}</pre></td></tr>" -f
            [System.Net.WebUtility]::HtmlEncode([string]$result.Status),
            [System.Net.WebUtility]::HtmlEncode([string]$result.Kind),
            [System.Net.WebUtility]::HtmlEncode([string]$result.Status),
            [System.Net.WebUtility]::HtmlEncode([string]$name),
            [System.Net.WebUtility]::HtmlEncode([string]$result.Detail)))
    }
    $lines.Add('</tbody></table></body></html>')
    return ($lines -join "`r`n")
}

function Write-LipaReportFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][psobject]$Model,
        [Parameter(Mandatory)][string]$OutputDirectory,
        [string]$Name = 'Lipa-Endpoint'
    )

    $safeName = [regex]::Replace($Name, '[^A-Za-z0-9._-]', '_').Trim('_')
    if (-not $safeName) { $safeName = 'Lipa-Endpoint' }
    New-Item -Path $OutputDirectory -ItemType Directory -Force -ErrorAction Stop | Out-Null
    $base = Join-Path $OutputDirectory ("{0}_{1}_{2}" -f
        $safeName, (Get-Date -Format 'yyyyMMdd-HHmmss'), `
        [guid]::NewGuid().ToString('N').Substring(0, 8))
    $encoding = New-Object System.Text.UTF8Encoding($false)
    $files = [ordered]@{
        Json = "$base.json"
        Txt  = "$base.txt"
        Html = "$base.html"
    }
    $contents = @{
        Json = ConvertTo-Json -InputObject $Model -Depth 8
        Txt  = ConvertTo-LipaTextReport -Model $Model
        Html = ConvertTo-LipaHtmlReport -Model $Model
    }

    foreach ($format in $files.Keys) {
        $temporaryPath = "$($files[$format]).$([guid]::NewGuid().ToString('N')).tmp"
        try {
            [System.IO.File]::WriteAllText($temporaryPath, $contents[$format], $encoding)
            [System.IO.File]::Move($temporaryPath, $files[$format])
        }
        catch {
            if (Test-Path -LiteralPath $temporaryPath) {
                Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
            }
            throw
        }
    }

    return [pscustomobject]$files
}

function Get-LipaEndpointConfig {
    [CmdletBinding()]
    param([string]$Path = (Join-Path $PSScriptRoot 'Lipa.Endpoint.Data.psd1'))

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Endpointconfig niet gevonden: $Path"
    }

    $configuration = Import-PowerShellDataFile -Path $Path -ErrorAction Stop
    if ($configuration.SchemaVersion -ne 1 -or
        -not $configuration.Profiles -or
        -not $configuration.Deploy -or
        -not $configuration.Handover) {
        throw "Endpointconfig heeft een ongeldig schema: $Path"
    }

    foreach ($profileName in @('Werk', 'Gaming')) {
        $profile = $configuration.Profiles[$profileName]
        if (-not $profile -or $profile.MinMemoryGB -le 0 -or
            $profile.MaxHostnameLength -lt 1 -or $profile.MaxHostnameLength -gt 15) {
            throw "Endpointprofiel '$profileName' ontbreekt of is ongeldig."
        }
    }

    return $configuration
}

function Test-LipaHostname {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [int]$MaxLength = 15
    )

    return ($MaxLength -ge 1 -and $Name.Length -le $MaxLength -and
        $Name -notmatch '^\d+$' -and
        $Name -match '^[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?$')
}

# Added shared, side-effect-free vendor/model classification for audit reports.
function Get-LipaVendorReadiness {
    [CmdletBinding()]
    param(
        [AllowEmptyString()][string]$Manufacturer,
        [AllowEmptyString()][string]$Model,
        [AllowEmptyString()][string]$ProductNumber,
        [AllowEmptyString()][string]$BaseBoardProduct,
        [string[]]$Evidence = @()
    )

    $vendor = if ($Manufacturer -match '(?i)HP|Hewlett.?Packard') {
        'HP'
    }
    elseif ($Manufacturer -match '(?i)Lenovo') {
        'Lenovo'
    }
    elseif ($Manufacturer -match '(?i)Dell') {
        'Dell'
    }
    else {
        'Other'
    }

    $modelType = 'Niet herkend'
    $definitions = @()
    switch ($vendor) {
        'Lenovo' {
            if ($Model -match '(?i)ThinkPad|ThinkCentre|ThinkBook') {
                $modelType = 'Zakelijk'
                $vantageName = 'Lenovo Commercial Vantage'
                $vantageId = '9NR5B8GVVM13'
                $vantageOptional = $false
            }
            elseif ($Model -match '(?i)IdeaPad|IdeaCentre|Yoga|Legion') {
                $modelType = 'Consument'
                $vantageName = 'Lenovo Vantage'
                $vantageId = '9WZDNCRFJ4MV'
                $vantageOptional = $false
            }
            else {
                $vantageName = 'Lenovo Vantage (modeltype niet herkend)'
                $vantageId = $null
                $vantageOptional = $true
            }
            $definitions = @(
                @{
                    Name = $vantageName
                    InstallId = $vantageId
                    Source = 'msstore'
                    Optional = $vantageOptional
                    Patterns = @(
                        '*Lenovo Commercial Vantage*',
                        '*LenovoCommercialVantage*',
                        '*Lenovo Vantage*',
                        '*LenovoCompanion*',
                        '*LenovoSettingsforEnterprise*'
                    )
                },
                @{
                    Name = 'Lenovo System Update'
                    InstallId = 'Lenovo.SystemUpdate'
                    Source = 'winget'
                    Optional = $false
                    Patterns = @('*Lenovo System Update*', '*LenovoSystemUpdate*', '*tvsu.exe*')
                }
            )
        }
        'HP' {
            $modelType = if ($Model -match '(?i)EliteBook|ProBook|EliteDesk|ProDesk|ZBook|Z[0-9]') {
                'Zakelijk'
            }
            elseif ($Model -match '(?i)Pavilion|Envy|Spectre|Omen|Victus|Stream') {
                'Consument'
            }
            else {
                'Niet herkend'
            }
            $definitions = @(
                @{
                    Name = 'HP Support Assistant'
                    InstallId = '9WZDNCRFHVN5'
                    Source = 'msstore'
                    Optional = $false
                    Patterns = @('*HP Support Assistant*', '*HPSupportAssistant*', '*AD2F1837.HPSupportAssistant*')
                },
                @{
                    Name = 'HP Image Assistant'
                    InstallId = 'HP.ImageAssistant'
                    Source = 'winget'
                    Optional = $true
                    Patterns = @('*HP Image Assistant*', '*HPImageAssistant.exe*')
                },
                @{
                    Name = 'HP Client Management Script Library'
                    InstallId = $null
                    Source = 'PowerShell Gallery'
                    Optional = $true
                    Patterns = @('*HPCMSL*')
                }
            )
        }
        'Dell' {
            $modelType = if ($Model -match '(?i)Latitude|OptiPlex|Precision|Vostro|PowerEdge') {
                'Zakelijk'
            }
            elseif ($Model -match '(?i)Inspiron|XPS|Alienware') {
                'Consument'
            }
            else {
                'Niet herkend'
            }
            $definitions = @(
                @{
                    Name = 'Dell Command | Update'
                    InstallId = 'Dell.CommandUpdate'
                    Source = 'winget'
                    Optional = $false
                    Patterns = @('*Dell Command*Update*', '*dcu-cli.exe*')
                }
            )
        }
    }

    $tools = New-Object 'System.Collections.Generic.List[object]'
    foreach ($definition in $definitions) {
        $present = $false
        foreach ($entry in $Evidence) {
            if ($null -eq $entry) { continue }
            foreach ($pattern in $definition.Patterns) {
                if ([string]$entry -like $pattern) {
                    $present = $true
                    break
                }
            }
            if ($present) { break }
        }
        $tools.Add([pscustomobject]@{
            Name = $definition.Name
            InstallId = $definition.InstallId
            Source = $definition.Source
            Optional = $definition.Optional
            Present = $present
        })
    }

    return [pscustomobject]@{
        Vendor = $vendor
        Manufacturer = $Manufacturer
        Model = $Model
        ModelType = $modelType
        ProductNumber = $ProductNumber
        BaseBoardProduct = $BaseBoardProduct
        Tools = $tools.ToArray()
        MissingRequired = @($tools | Where-Object { -not $_.Present -and -not $_.Optional })
        MissingOptional = @($tools | Where-Object { -not $_.Present -and $_.Optional })
    }
}

function Test-LipaAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Start-LipaElevatedProcess {
    [CmdletBinding()]
    param(
        [string]$ScriptPath,
        [string]$ScriptText,
        [System.Collections.IDictionary]$Parameters = @{}
    )

    $parameterTable = @{}
    foreach ($key in $Parameters.Keys) {
        $value = $Parameters[$key]
        if ($value -is [switch]) { $value = [bool]$value }
        $parameterTable[$key] = $value
    }

    $serialized = [Management.Automation.PSSerializer]::Serialize($parameterTable)
    $parameterData = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($serialized))
    $command = '$p=[Management.Automation.PSSerializer]::Deserialize([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String(''' +
        $parameterData + '''))); '

    if ($ScriptPath -and (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) {
        $command += "& '" + $ScriptPath.Replace("'", "''") + "' @p"
    }
    elseif (-not [string]::IsNullOrWhiteSpace($ScriptText)) {
        $sourceData = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($ScriptText))
        $command += '$s=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(''' +
            $sourceData + ''')); $b=[scriptblock]::Create($s); & $b @p'
    }
    else {
        throw 'Elevatie mislukt: geen lokaal scriptpad of bronscript beschikbaar.'
    }

    $hostPath = (Get-Process -Id $PID).Path
    if (-not $hostPath) {
        $hostPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    }

    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    try {
        Start-Process -FilePath $hostPath -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded
        ) -Verb RunAs -ErrorAction Stop | Out-Null
    }
    catch {
        throw "Administratorproces kon niet gestart worden: $($_.Exception.Message)"
    }
    return $true
}

Export-ModuleMember -Function @(
    'New-LipaRunContext',
    'Add-LipaResult',
    'Add-LipaAction',
    'Add-LipaCheck',
    'Add-LipaWarning',
    'Get-LipaCollectionItems',
    'Find-LipaDesktopFile',
    'Invoke-LipaStep',
    'Get-LipaReportModel',
    'ConvertTo-LipaTextReport',
    'ConvertTo-LipaHtmlReport',
    'Write-LipaReportFiles',
    'Get-LipaEndpointConfig',
    'Get-LipaVendorReadiness',
    'Test-LipaHostname',
    'Test-LipaAdministrator',
    'Start-LipaElevatedProcess'
)
