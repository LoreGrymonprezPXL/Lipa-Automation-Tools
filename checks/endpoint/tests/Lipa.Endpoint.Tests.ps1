$ErrorActionPreference = 'Stop'

$endpointRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $endpointRoot 'Lipa.Endpoint.psm1') -Force

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$config = Get-LipaEndpointConfig -Path (Join-Path $endpointRoot 'Lipa.Endpoint.Data.psd1')
Assert-True ($config.Profiles.Werk.MinMemoryGB -eq 8) 'Werk-profiel ontbreekt.'
Assert-True ($config.Handover.AppCatalog.Count -gt 0) 'Softwarecatalogus ontbreekt.'
Assert-True ($config.Handover.DebloatRules.Count -gt 0) 'Debloatregels ontbreken.'
Assert-True (Test-LipaHostname -Name 'LIPA-PC01' -MaxLength 15) 'Een geldige hostname werd geweigerd.'
Assert-True (-not (Test-LipaHostname -Name '-LIPA-PC01' -MaxLength 15)) 'Een hostname met koppelteken vooraan werd aanvaard.'
Assert-True (-not (Test-LipaHostname -Name 'LIPA-PC01-' -MaxLength 15)) 'Een hostname met koppelteken achteraan werd aanvaard.'
Assert-True (-not (Test-LipaHostname -Name '12345' -MaxLength 15)) 'Een volledig numerieke hostname werd aanvaard.'
Assert-True (-not (Test-LipaHostname -Name 'TOO-LONG-HOSTNAME' -MaxLength 15)) 'Een te lange hostname werd aanvaard.'

$emptyCollection = [pscustomobject]@{ Count = 0; Values = @() }
$emptyCollection | Add-Member -MemberType ScriptMethod -Name Item -Value {
    param([int]$Index)
    throw "Index $Index buiten bereik"
}
Assert-True (@(Get-LipaCollectionItems -Collection $null).Count -eq 0) 'Een null-collectie werd niet veilig verwerkt.'
Assert-True (@(Get-LipaCollectionItems -Collection $emptyCollection).Count -eq 0) 'Een lege collectie werd niet veilig verwerkt.'

$shrinkingCollection = [pscustomobject]@{ Count = 2; Values = @('Update A', 'Update B') }
$shrinkingCollection | Add-Member -MemberType ScriptMethod -Name Item -Value {
    param([int]$Index)
    $this.Count = 1
    return $this.Values[$Index]
}
$shrinkingItems = @(Get-LipaCollectionItems -Collection $shrinkingCollection)
Assert-True ($shrinkingItems.Count -eq 1 -and $shrinkingItems[0] -eq 'Update A') `
    'Een collectie die tijdens het lezen kleiner werd veroorzaakte een indexfout.'

$invalidCollection = [pscustomobject]@{ Count = 1 }
$invalidCollection | Add-Member -MemberType ScriptMethod -Name Item -Value {
    param([int]$Index)
    throw "Index $Index buiten bereik"
}
$invalidCollectionReported = $false
try {
    Get-LipaCollectionItems -Collection $invalidCollection -CollectionName 'testcollectie' | Out-Null
}
catch {
    $invalidCollectionReported = $_.Exception.Message -match 'Index 0 van testcollectie'
}
Assert-True $invalidCollectionReported 'Een ongeldige collectie-index werd niet expliciet gemeld.'

$nullCountCollection = [pscustomobject]@{ Count = $null }
$nullCountReported = $false
try {
    Get-LipaCollectionItems -Collection $nullCountCollection | Out-Null
}
catch {
    $nullCountReported = $_.Exception.Message -match 'Count is null'
}
Assert-True $nullCountReported 'Een collectie met een null Count werd als lege lijst behandeld.'

$desktopTestRoot = Join-Path ([IO.Path]::GetTempPath()) (
    'Lipa-Desktop-Test-' + [guid]::NewGuid().ToString('N')
)
$firstDesktop = Join-Path $desktopTestRoot 'First'
$secondDesktop = Join-Path $desktopTestRoot 'Second'
New-Item -Path $firstDesktop, $secondDesktop -ItemType Directory -Force | Out-Null
try {
    $expectedDesktopFile = Join-Path $secondDesktop 'SOS Lipa.exe'
    Set-Content -LiteralPath $expectedDesktopFile -Value 'test'
    $foundDesktopFile = Find-LipaDesktopFile -DesktopPaths @($firstDesktop, $secondDesktop) `
        -FileName 'SOS Lipa.exe'
    Assert-True ($foundDesktopFile.FullName -eq $expectedDesktopFile) `
        'Een bestand in een van meerdere bureaubladpaden werd niet gevonden.'
    $missingDesktopFile = Find-LipaDesktopFile -DesktopPaths @($firstDesktop) `
        -FileName 'SOS Lipa.exe'
    Assert-True ($null -eq $missingDesktopFile) 'Een ontbrekend bureaubladbestand werd als aanwezig gemeld.'
}
finally {
    if (Test-Path -LiteralPath $desktopTestRoot) {
        Remove-Item -LiteralPath $desktopTestRoot -Recurse -Force
    }
}

$context = New-LipaRunContext -Metadata @{ Workflow = 'Test'; Hostname = 'TEST-PC' }
$operationCount = 0
$first = Invoke-LipaStep -Context $context -Id 'baseline.timezone' -Name 'Tijdzone instellen' `
    -Operation { $script:operationCount++; 'Tijdzone ingesteld' }
$second = Invoke-LipaStep -Context $context -Id 'baseline.timezone' -Name 'Tijdzone instellen' `
    -Operation { $script:operationCount++; 'Onverwachte tweede uitvoering' }
Assert-True ($script:operationCount -eq 1) 'Een stap is dubbel uitgevoerd binnen dezelfde run.'
Assert-True ($second.Id -eq $first.Id) 'Een herhaalde stap leverde niet hetzelfde resultaat.'
Assert-True ($context.Results.Count -eq 1) 'Een herhaalde stap maakte een dubbel resultaat.'

$quietContext = New-LipaRunContext
$quietCount = 0
$quietFirst = Invoke-LipaStep -Context $quietContext -Id 'deploy.package' `
    -Name 'Software installeren' -Quiet `
    -Operation { $script:quietCount++; 'Pakket aanwezig' }
$quietSecond = Invoke-LipaStep -Context $quietContext -Id 'deploy.package' `
    -Name 'Software installeren' -Quiet `
    -Operation { $script:quietCount++; 'Onverwachte tweede uitvoering' }
Assert-True ($script:quietCount -eq 1) 'Een stille stap werd dubbel uitgevoerd.'
Assert-True ($quietFirst.Output -eq 'Pakket aanwezig') 'De stapuitvoer ging verloren.'
Assert-True ($quietSecond.Status -eq 'Succeeded') 'De herhaalde stapstatus is niet behouden.'
Assert-True ($quietContext.Actions.Count -eq 0) 'Een stille stap maakte een dubbel rapportresultaat.'

$testCount = 0
$alreadyCompliant = Invoke-LipaStep -Context $context -Id 'baseline.firewall' -Name 'Firewall inschakelen' `
    -Test { $true } -Operation { $script:testCount++; 'Niet uitvoeren' }
Assert-True ($script:testCount -eq 0) 'Een al conforme stap is toch uitgevoerd.'
Assert-True ($alreadyCompliant.Status -eq 'Skipped') 'De conforme stap heeft geen skip-status.'

Add-LipaCheck -Context $context -Section 'Windows' -Name 'Tijdzone' `
    -Status WARN -Detail '<script>alert(1)</script>' | Out-Null
$model = Get-LipaReportModel -Context $context
Assert-True ($model.Outcome -eq 'WARN') 'Rapportuitkomst komt niet overeen met de controles.'
Assert-True ($model.Counts.WARN -eq 1) 'Waarschuwingsaantal klopt niet.'
$html = ConvertTo-LipaHtmlReport -Model $model
Assert-True ($html -notmatch '<script>alert') 'HTML-rapport encodeert invoer niet.'
Assert-True ($html -match '&lt;script&gt;') 'HTML-rapport bevat geen ge-encodeerde details.'

$updatedContext = New-LipaRunContext
Add-LipaCheck -Context $updatedContext -Id 'check|hostname' -Section 'Toestel' `
    -Name 'Hostname' -Status WARN -Detail 'Oude naam' | Out-Null
Add-LipaCheck -Context $updatedContext -Id 'check|hostname' -Section 'Toestel' `
    -Name 'Hostname' -Status OK -Detail 'Nieuwe naam' | Out-Null
$updatedModel = Get-LipaReportModel -Context $updatedContext
Assert-True ($updatedModel.Checks.Count -eq 1) 'Een bijgewerkte controle is dubbel opgenomen.'
Assert-True ($updatedModel.Outcome -eq 'OK') 'Een verouderde waarschuwing bleef in het rapport staan.'

$failedContext = New-LipaRunContext
$stepFailureReported = $false
try {
    Invoke-LipaStep -Context $failedContext -Id 'software.install' `
        -Name 'Software installeren' -Operation { throw 'Installatiefout' } | Out-Null
}
catch {
    $stepFailureReported = $_.Exception.Message -eq 'Installatiefout'
}
Assert-True $stepFailureReported 'Een mislukte stap werd niet expliciet teruggegeven.'
$failedModel = Get-LipaReportModel -Context $failedContext
Assert-True ($failedModel.Outcome -eq 'FAIL') 'Een mislukte actie resulteerde niet in een FAIL-rapport.'

$outputDirectory = Join-Path ([IO.Path]::GetTempPath()) (
    'Lipa-Endpoint-Test-' + [guid]::NewGuid().ToString('N')
)
try {
    $files = Write-LipaReportFiles -Model $model -OutputDirectory $outputDirectory `
        -Name 'Test apparaat'
    Assert-True (Test-Path -LiteralPath $files.Json) 'JSON-rapport ontbreekt.'
    Assert-True (Test-Path -LiteralPath $files.Txt) 'TXT-rapport ontbreekt.'
    Assert-True (Test-Path -LiteralPath $files.Html) 'HTML-rapport ontbreekt.'
    $savedModel = Get-Content -LiteralPath $files.Json -Raw | ConvertFrom-Json
    Assert-True ($savedModel.RunId -eq $model.RunId) 'JSON-rapport bevat een ander run-ID.'
    $secondFiles = Write-LipaReportFiles -Model $model -OutputDirectory $outputDirectory `
        -Name 'Test apparaat'
    Assert-True ($secondFiles.Json -ne $files.Json) 'Een tweede rapport overschreef een bestaand rapport.'
    Assert-True (Test-Path -LiteralPath $secondFiles.Json) 'Het tweede JSON-rapport ontbreekt.'
}
finally {
    if (Test-Path -LiteralPath $outputDirectory) {
        Remove-Item -LiteralPath $outputDirectory -Recurse -Force
    }
}

Remove-Module Lipa.Endpoint
Write-Host 'Lipa.Endpoint tests passed.'
