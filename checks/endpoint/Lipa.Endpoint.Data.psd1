@{
    SchemaVersion = 1
    Profiles = @{
        Werk = @{
            MinMemoryGB = 8
            MaxHostnameLength = 15
            DefaultPowerPlan = 'balanced'
            DefaultModules = @('1', '2')
        }
        Gaming = @{
            MinMemoryGB = 16
            MaxHostnameLength = 15
            DefaultPowerPlan = 'high'
            DefaultModules = @('1', '2')
        }
    }
    Integrations = @{
        HelpdeskUrl = 'https://www.lipa.be'
        SplashtopUrl = 'https://my.splashtop.eu/sos/packages/download/XW2PS2PZ5KSKEU'
        SplashtopDesktopName = 'SOS Lipa.exe'
    }
    Security = @{
        MinimumPasswordLength = 10
        MinimumPasswordComplexity = 1
        DefaultAdminUser = 'Clientadmin'
    }
    Deploy = @{
        Office = @{
            DownloadUrl = 'https://officecdn.microsoft.com/pr/wsus/setup.exe'
            ProductId = 'O365BusinessRetail'
            Architecture = '64'
            Channel = 'Current'
            Language = 'nl-nl'
        }
        BasicPackages = @(
            @{ Id = 'Google.Chrome'; Name = 'Google Chrome' },
            @{ Id = 'Mozilla.Firefox'; Name = 'Mozilla Firefox' },
            @{ Id = 'Adobe.Acrobat.Reader.64-bit'; Name = 'Adobe Acrobat Reader DC' }
        )
        OptionalPackages = @(
            @{ Id = 'Foxit.FoxitReader'; Name = 'Foxit Reader' },
            @{ Id = '7zip.7zip'; Name = '7-Zip' },
            @{ Id = 'VideoLAN.VLC'; Name = 'VLC' }
        )
        EidPackages = @(
            @{ Id = 'BelgianGovernment.eIDmiddleware'; Name = 'Belgische e-ID middleware' },
            @{ Id = 'BelgianGovernment.eIDViewer'; Name = 'Belgische e-ID Viewer' }
        )
        VpnPackage = @{ Id = 'OpenVPNTechnologies.OpenVPNConnect'; Name = 'OpenVPN Connect' }
        TimeZoneId = 'Romance Standard Time'
        RegionGeoId = 21
        DefaultModules = @('1', '2')
        DebloatPatterns = @(
            '*CandyCrush*', '*BubbleWitch*', '*FarmVille*',
            '*MarchofEmpires*', '*TikTok*', '*Disney*',
            '*McAfee*', '*WildTangent*'
        )
        HelpdeskUrl = 'https://www.lipa.be'
        TicketOutputPath = 'C:\Temp\Lipa-Ticket-Output.txt'
    }
    Handover = @{
        AdminUser = 'Clientadmin'
        MinimumPasswordLength = $null
        MaximumPasswordAgeDays = $null
        OutputDirectory = 'C:\temp'
        AppCatalog = @(
            @{ Name = 'Splashtop SOS (Lipa)'; Special = 'Splashtop'; Default = @('Werk', 'Gaming') },
            @{ Name = 'RustDesk'; Winget = 'RustDesk.RustDesk'; Choco = @('rustdesk'); Match = '*RustDesk*'; Default = @('Werk') },
            @{ Name = 'Mozilla Firefox'; Winget = 'Mozilla.Firefox'; Choco = @('firefox'); Match = '*Firefox*'; Default = @('Werk', 'Gaming') },
            @{ Name = 'Google Chrome'; Winget = 'Google.Chrome'; Choco = @('googlechrome'); Match = '*Google Chrome*'; Default = @('Werk', 'Gaming') },
            @{ Name = 'Adobe Acrobat Reader'; Winget = 'Adobe.Acrobat.Reader.64-bit'; Choco = @('adobereader'); Match = '*Acrobat*'; Default = @('Werk', 'Gaming') },
            @{ Name = 'Foxit PDF Reader'; Winget = 'Foxit.FoxitReader'; Choco = @('foxitreader'); Match = '*Foxit*'; Default = @('Werk') },
            @{ Name = 'Belgian eID middleware'; Winget = 'BelgianGovernment.eIDmiddleware'; Choco = @('eid-belgium', 'belgian-eid-middleware'); Match = '*eID*Middleware*|*Belgium eID*'; Default = @('Werk') },
            @{ Name = 'Belgian eID viewer'; Winget = 'BelgianGovernment.eIDViewer'; Choco = @('eid-belgium-viewer', 'belgian-eid-viewer'); Match = '*eID*Viewer*'; Default = @('Werk') },
            @{ Name = 'OpenVPN Connect'; Winget = 'OpenVPNTechnologies.OpenVPNConnect'; Choco = @('openvpn-connect'); Match = '*OpenVPN Connect*'; Default = @('Werk') },
            @{ Name = 'VLC media player'; Winget = 'VideoLAN.VLC'; Choco = @('vlc'); Match = '*VLC*'; Default = @('Werk', 'Gaming') },
            @{ Name = 'Microsoft 365 Apps (licentie nodig)'; Winget = 'Microsoft.Office'; Choco = @('office365business', 'office365proplus'); Match = '*Microsoft 365*|*Office 16*'; Default = @(); Job = 'Office' },
            @{ Name = 'Steam'; Winget = 'Valve.Steam'; Choco = @('steam'); Match = '*Steam*'; Default = @('Gaming'); GamingOnly = $true },
            @{ Name = 'Epic Games Launcher'; Winget = 'EpicGames.EpicGamesLauncher'; Choco = @('epicgameslauncher'); Match = '*Epic Games Launcher*'; Default = @('Gaming'); GamingOnly = $true },
            @{ Name = 'Discord'; Winget = 'Discord.Discord'; Choco = @('discord'); Match = '*Discord*'; Default = @(); GamingOnly = $true },
            @{ Name = 'HP programmable key'; Winget = '9MW15F21R5G8'; Default = @('Werk'); Vendor = 'HP' },
            @{ Name = 'HP Support Assistant'; Choco = @('hpsupportassistant'); Match = '*HP Support Assistant*'; Default = @('Werk'); Vendor = 'HP' },
            @{ Name = 'HP Image Assistant'; Winget = 'HP.ImageAssistant'; Choco = @('hpimageassistant'); Match = '*HP Image Assistant*'; Default = @('Werk'); Vendor = 'HP' }
        )
        DebloatRules = @(
            @{ Level = 1; Kind = 'Win32'; Pattern = 'McAfee*'; Why = 'Trial antivirus' },
            @{ Level = 1; Kind = 'Win32'; Pattern = 'WebAdvisor*'; Why = 'McAfee adware' },
            @{ Level = 1; Kind = 'Win32'; Pattern = 'Norton*'; Why = 'Trial antivirus' },
            @{ Level = 1; Kind = 'Win32'; Pattern = 'Avast*'; Why = 'Concurrerend antivirus' },
            @{ Level = 1; Kind = 'Win32'; Pattern = 'AVG*'; Why = 'Concurrerend antivirus' },
            @{ Level = 1; Kind = 'Win32'; Pattern = 'WildTangent*'; Why = 'Spelletjes-adware' },
            @{ Level = 1; Kind = 'Win32'; Pattern = 'ExpressVPN*'; Why = 'Trial VPN' },
            @{ Level = 1; Kind = 'Win32'; Pattern = 'Dropbox promotion*'; Why = 'OEM promo' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*CandyCrush*'; Why = 'Promo-spel' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*BubbleWitch*'; Why = 'Promo-spel' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*FarmVille*'; Why = 'Promo-spel' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*MarchofEmpires*'; Why = 'Promo-spel' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*RoyalRevolt*'; Why = 'Promo-spel' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*TikTok*'; Why = 'Promo-app' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*Disney*'; Why = 'Promo-app' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*Netflix*'; Why = 'Promo-app' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*Facebook*'; Why = 'Promo-app' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*Instagram*'; Why = 'Promo-app' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*Twitter*'; Why = 'Promo-app' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*Hulu*'; Why = 'Promo-app' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*Booking*'; Why = 'Promo-app' },
            @{ Level = 1; Kind = 'Appx'; Pattern = '*AmazonPrimeVideo*'; Why = 'Promo-app' },
            @{ Level = 2; Kind = 'Appx'; Pattern = 'Microsoft.MicrosoftSolitaireCollection'; Why = 'Spelletjes' },
            @{ Level = 2; Kind = 'Appx'; Pattern = 'Microsoft.Getstarted'; Why = 'Tips' },
            @{ Level = 2; Kind = 'Appx'; Pattern = 'Microsoft.549981C3F5F10'; Why = 'Cortana' },
            @{ Level = 2; Kind = 'Appx'; Pattern = 'Microsoft.MixedReality.Portal'; Why = 'Mixed Reality' },
            @{ Level = 3; Kind = 'Appx'; Pattern = '*Spotify*'; Why = 'Optionele media-app' },
            @{ Level = 3; Kind = 'Appx'; Pattern = 'Clipchamp*'; Why = 'Optionele videobewerker' },
            @{ Level = 3; Kind = 'Appx'; Pattern = 'Microsoft.BingNews'; Why = 'Nieuws' },
            @{ Level = 3; Kind = 'Appx'; Pattern = 'Microsoft.BingWeather'; Why = 'Weer' },
            @{ Level = 3; Kind = 'Appx'; Pattern = 'Microsoft.People'; Why = 'Contacten-app' },
            @{ Level = 3; Kind = 'Appx'; Pattern = 'Microsoft.YourPhone'; Why = 'Phone Link' },
            @{ Level = 3; Kind = 'Appx'; Pattern = 'Microsoft.WindowsMaps'; Why = 'Kaarten' },
            @{ Level = 3; Kind = 'Appx'; Pattern = 'Microsoft.Copilot'; Why = 'Copilot-app' },
            @{ Level = 3; Kind = 'Appx'; Pattern = 'MicrosoftCorporationII.MicrosoftFamily'; Why = 'Family' },
            @{ Level = 3; Kind = 'Appx'; Pattern = 'Microsoft.Windows.DevHome'; Why = 'Dev Home' },
            @{ Level = 3; Kind = 'Appx'; Pattern = 'Microsoft.BingSearch'; Why = 'Bing-zoeken' }
        )
    }
}
