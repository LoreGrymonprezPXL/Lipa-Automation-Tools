function Import-LipaEndpointRuntime {
    [CmdletBinding()]
    param([string]$ApplicationRoot)

    $moduleRoot = if ($ApplicationRoot) {
        Join-Path $ApplicationRoot 'endpoint'
    }
    else {
        Join-Path $env:TEMP 'LipaEndpointRuntime'
    }
    $modulePath = Join-Path $moduleRoot 'Lipa.Endpoint.psm1'
    $configPath = Join-Path $moduleRoot 'Lipa.Endpoint.Data.psd1'

    if (-not $ApplicationRoot) {
        New-Item -Path $moduleRoot -ItemType Directory -Force -ErrorAction Stop | Out-Null
        $baseUrl = 'https://raw.githubusercontent.com/LoreGrymonprezPXL/Lipa-Automation-Tools/refs/heads/main/checks/endpoint'
        $previousProtocol = [Net.ServicePointManager]::SecurityProtocol
        try {
            if ($PSVersionTable.PSVersion.Major -lt 6) {
                [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            }
            Invoke-WebRequest -Uri "$baseUrl/Lipa.Endpoint.psm1" `
                -OutFile $modulePath -UseBasicParsing -ErrorAction Stop
            Invoke-WebRequest -Uri "$baseUrl/Lipa.Endpoint.Data.psd1" `
                -OutFile $configPath -UseBasicParsing -ErrorAction Stop
        }
        finally {
            if ($PSVersionTable.PSVersion.Major -lt 6) {
                [Net.ServicePointManager]::SecurityProtocol = $previousProtocol
            }
        }
    }

    if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf) -or
        -not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
        throw "De Lipa Endpoint-runtime ontbreekt in '$moduleRoot'."
    }

    Import-Module -Name $modulePath -Force -ErrorAction Stop
    return Get-LipaEndpointConfig -Path $configPath
}
