#requires -Version 5.1
# Hardened edition:
# - WinGet is optional and disabled by default.
# - Downloads use retries, redirects, decompression, progress and idle timeouts.
# - NVIDIA uses an official generic Game Ready lookup and does not inspect hardware.
# - Files are written through a .partial file before being finalized; retries
#   resume from that file when the server supports HTTP Range.
[CmdletBinding()]
param(
    [string]$Destination,
    [string[]]$Include = @('*'),
    [switch]$List,
    [switch]$ResolveOnly,
    [switch]$Force,
    [switch]$KeepPartialFiles,
    [switch]$UseWinGet,
    [ValidateRange(1, 10)]
    [int]$Retries = 3,
    [ValidateRange(60, 14400)]
    [int]$DownloadTimeoutSec = 7200,
    [ValidateRange(15, 600)]
    [int]$ReadTimeoutSec = 45
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ([string]::IsNullOrWhiteSpace($Destination)) {
    # Keep downloads out of System32 and use the same location for local and
    # remote execution: the signed-in user's Downloads folder.
    $Destination = Join-Path ([Environment]::GetFolderPath('UserProfile')) 'Downloads\Software-Installers'
}
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$script:UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36'
$script:TimeoutSec = 45
$script:ProbeTimeoutSec = 20
$script:DownloadTimeoutSec = $DownloadTimeoutSec
$script:RetryCount = $Retries
$script:ReadTimeoutSec = $ReadTimeoutSec
$script:UseWinGet = [bool]$UseWinGet

function New-WebClient([int]$TimeoutSec = $script:TimeoutSec) {
    Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue

    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $true
    $handler.AutomaticDecompression =
        [Net.DecompressionMethods]::GZip -bor
        [Net.DecompressionMethods]::Deflate

    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds([Math]::Max(1, $TimeoutSec))
    $client.DefaultRequestHeaders.UserAgent.ParseAdd($script:UserAgent)
    $client.DefaultRequestHeaders.Accept.ParseAdd('*/*')

    return $client
}

function Set-DownloadReferrer($Client, [string]$Uri) {
    $hostName = ([Uri]$Uri).Host
    if ($hostName -match '(?i)\.techpowerup\.com$') {
        $Client.DefaultRequestHeaders.Referrer = [Uri]'https://www.techpowerup.com/'
    } elseif ($hostName -eq 'download.wagnardsoft.com') {
        $Client.DefaultRequestHeaders.Referrer = [Uri]'https://www.wagnardsoft.com/'
    } elseif ($hostName -eq 'drivers.amd.com') {
        $Client.DefaultRequestHeaders.Referrer = [Uri]'https://www.amd.com/'
    }
}

function Get-Text([string]$Uri, [int]$TimeoutSec = $script:TimeoutSec) {
    $client = New-WebClient $TimeoutSec
    $response = $null

    try {
        $response = $client.GetAsync($Uri).GetAwaiter().GetResult()
        [void]$response.EnsureSuccessStatusCode()
        return $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    }
    finally {
        if ($response) { $response.Dispose() }
        $client.Dispose()
    }
}

function ConvertTo-AbsoluteUri([string]$BaseUri, [string]$Value) {
    $decoded = [Net.WebUtility]::HtmlDecode($Value.Trim())
    if ($decoded -match '^(javascript:|mailto:|#)') { return $null }
    try { return ([Uri]::new([Uri]$BaseUri, $decoded)).AbsoluteUri } catch { return $null }
}

function Get-Links([string]$PageUri, [string]$Html) {
    $pattern = '(?is)(?:href|src|data-url|data-href|data-download)\s*=\s*["''](?<u>[^"''<>]+)["'']'
    @([regex]::Matches($Html, $pattern) | ForEach-Object {
        ConvertTo-AbsoluteUri $PageUri $_.Groups['u'].Value
    } | Where-Object { $_ } | Select-Object -Unique)
}

function Get-FileNameFromResponse($Response, [string]$FallbackUri) {
    $cd = $Response.Content.Headers.ContentDisposition
    if ($cd) {
        $name = $cd.FileNameStar
        if (-not $name) { $name = $cd.FileName }
        if ($name) { return [IO.Path]::GetFileName($name.Trim('"')) }
    }
    $leaf = [IO.Path]::GetFileName(([Uri]$Response.RequestMessage.RequestUri).AbsolutePath)
    if ($leaf -match '\.(exe|msi|zip|7z)$') { return [Uri]::UnescapeDataString($leaf) }
    $leaf = [IO.Path]::GetFileName(([Uri]$FallbackUri).AbsolutePath)
    if ($leaf -match '\.(exe|msi|zip|7z)$') { return [Uri]::UnescapeDataString($leaf) }
    return $null
}

function Test-AssetUrl([string]$Uri, [string]$FallbackName) {
    $client = New-WebClient $script:ProbeTimeoutSec
    try {
        Set-DownloadReferrer $client $Uri
        $request = [Net.Http.HttpRequestMessage]::new(
            [Net.Http.HttpMethod]::Get,
            $Uri
        )
        $request.Headers.Range = [Net.Http.Headers.RangeHeaderValue]::new(0, 0)
        $response = $client.SendAsync($request, [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        try {
            if (-not $response.IsSuccessStatusCode) { return $null }
            $type = [string]$response.Content.Headers.ContentType.MediaType
            $name = Get-FileNameFromResponse $response $Uri
            if (-not $name -and $FallbackName) { $name = $FallbackName }
            $looksLikeFile = $name -match '\.(exe|msi|zip|7z)$'
            if ($type -match 'text/html') { return $null }
            if (-not $looksLikeFile) { return $null }
            [pscustomobject]@{ Uri = [string]$response.RequestMessage.RequestUri; FileName = $name }
        } finally { $response.Dispose(); $request.Dispose() }
    } catch { return $null }
    finally { $client.Dispose() }
}

function Get-CandidateScore([string]$Uri, [string]$Pattern) {
    $score = 0
    if ($Uri -match '\.(exe|msi|zip|7z)(?:\?|$)') { $score += 100 }
    if ($Uri -match $Pattern) { $score += 60 }
    if ($Uri -match '(?i)x64|win64|amd64|windows') { $score += 20 }
    if ($Uri -match '(?i)portable') { $score += 5 }
    if ($Uri -match '(?i)arm|linux|mac|source|checksum|torrent|beta') { $score -= 80 }
    return $score
}

function Resolve-PageAsset([string]$PageUri, [string]$Pattern) {
    Write-Host "  Checking official page..."
    $pageTimeout = if (([Uri]$PageUri).Host -match 'amd\.com$') { 30 } else { $script:TimeoutSec }
    $html = Get-Text $PageUri $pageTimeout
    $links = @(Get-Links $PageUri $html)
    $direct = @($links | Where-Object {
        $_ -match '\.(exe|msi|zip|7z)(?:\?|$)' -and $_ -match $Pattern
    })
    $isTechPowerUp = ([Uri]$PageUri).Host -eq 'www.techpowerup.com'

    # Many vendor pages put mirrors one click behind a download button.
    # TechPowerUp is handled separately below; crawling its many download
    # controls can otherwise turn one unavailable mirror into a long wait.
    if (-not $direct -and -not $isTechPowerUp) {
        $subPages = @($links | Where-Object {
            $_ -match '(?i)(download|mirror|get-file)' -and ([Uri]$_).Host -eq ([Uri]$PageUri).Host
        } | Select-Object -First 2)
        foreach ($subPage in $subPages) {
            try {
                $subHtml = Get-Text $subPage
                $direct += @(Get-Links $subPage $subHtml | Where-Object {
                    $_ -match '\.(exe|msi|zip|7z)(?:\?|$)' -and $_ -match $Pattern
                })
            } catch { Write-Verbose "Could not open intermediate page $subPage" }
        }
    }

    # TechPowerUp exposes the current file name in the page but creates mirror
    # links interactively. Its documented package-manager mirrors accept the
    # current file name at /files/<name>, so try those official hosts as well.
    if ($isTechPowerUp) {
        $names = @([regex]::Matches($html, '(?i)[A-Za-z0-9][A-Za-z0-9._+() -]{2,}\.(?:exe|msi|zip|7z)') |
            ForEach-Object { $_.Value } | Where-Object { $_ -match $Pattern } | Select-Object -Unique)
        foreach ($name in $names) {
            $escapedName = [Uri]::EscapeDataString($name).Replace('%20', ' ')
            foreach ($mirror in @('us1-dl','us3-dl','uk1-dl')) {
                $direct += "https://${mirror}.techpowerup.com/files/$escapedName"
            }
        }
    }

    $candidates = @($direct | Select-Object -Unique | Sort-Object { -(Get-CandidateScore $_ $Pattern) } | Select-Object -First 6)
    if ($candidates) { Write-Host "  Verifying $($candidates.Count) candidate URL(s)..." }
    foreach ($candidate in $candidates) {
        $verified = Test-AssetUrl $candidate
        if ($verified) { return $verified }
    }
    throw "No verifiable installer link was found on the official page: $PageUri"
}

function Resolve-GitHubRelease([string]$Repository, [string]$Pattern) {
    $api = "https://api.github.com/repos/$Repository/releases/latest"
    $release = Get-Text $api | ConvertFrom-Json
    $assets = @($release.assets | Where-Object { $_.name -match $Pattern } | Sort-Object {
        -(Get-CandidateScore $_.browser_download_url $Pattern)
    })
    if (-not $assets) { throw "The latest $Repository release has no matching asset ($Pattern)." }
    [pscustomobject]@{ Uri = [string]$assets[0].browser_download_url; FileName = [string]$assets[0].name }
}

function Resolve-WingetManifest([string]$PackageId, [string]$Pattern) {
    $parts = $PackageId.Split('.')
    $publisher = $parts[0]
    $package = ($parts | Select-Object -Skip 1) -join '/'
    $first = $publisher.Substring(0, 1).ToLowerInvariant()
    $basePath = "manifests/$first/$publisher/$package"
    $apiBase = 'https://api.github.com/repos/microsoft/winget-pkgs/contents'

    Write-Host "  Reading the Microsoft WinGet catalog..."
    $versions = @(Get-Text "$apiBase/$basePath" | ConvertFrom-Json | Where-Object { $_.type -eq 'dir' })
    if (-not $versions) { throw "WinGet package was not found: $PackageId" }
    $latest = $versions | Sort-Object {
        try { [version]$_.name } catch { [version]'0.0' }
    } -Descending | Select-Object -First 1
    $files = @(Get-Text $latest.url | ConvertFrom-Json)
    $installerFile = $files | Where-Object name -match '\.installer\.yaml$' | Select-Object -First 1
    if (-not $installerFile) { throw "WinGet installer manifest was not found: $PackageId" }
    $installerDetails = Get-Text $installerFile.url | ConvertFrom-Json
    $yaml = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($installerDetails.content -replace '\s', '')))

    $match = [regex]::Match($yaml, '(?ms)Architecture:\s*x64\s+.*?InstallerUrl:\s*(?<u>\S+)')
    if (-not $match.Success) { $match = [regex]::Match($yaml, '(?m)^\s*InstallerUrl:\s*(?<u>\S+)') }
    if (-not $match.Success) { throw "WinGet manifest has no installer URL: $PackageId" }
    $uri = $match.Groups['u'].Value.Trim('"', "'")
    if ($uri -notmatch $Pattern) { throw "WinGet installer does not match the expected file type: $uri" }
    $name = [IO.Path]::GetFileName(([Uri]$uri).AbsolutePath)
    [pscustomobject]@{ Uri = $uri; FileName = [Uri]::UnescapeDataString($name) }
}

function Get-LatestMatchingFileName([string]$Html, [string]$FileRegex) {
    $names = @([regex]::Matches($Html, $FileRegex) | ForEach-Object { $_.Value } | Select-Object -Unique)
    if (-not $names) { return $null }
    return $names | Sort-Object {
        $number = [regex]::Match($_, '[0-9]+(?:\.[0-9]+)+').Value
        try { [version]$number } catch { [version]'0.0' }
    } -Descending | Select-Object -First 1
}

function Resolve-TechPowerUpManifest([string]$PageUri, [string]$PackageId, [string]$FileRegex) {
    Write-Host "  Reading the current version from TechPowerUp..."
    $html = Get-Text $PageUri
    $name = Get-LatestMatchingFileName $html $FileRegex
    if (-not $name) { throw "The current file name was not found on TechPowerUp: $PageUri" }
    $version = [regex]::Match($name, '[0-9]+(?:\.[0-9]+)+').Value
    if (-not $version) { throw "Could not parse version from: $name" }

    $parts = $PackageId.Split('.')
    $publisher = $parts[0]
    $package = ($parts | Select-Object -Skip 1) -join '/'
    $first = $publisher.Substring(0, 1).ToLowerInvariant()
    $manifestName = "$PackageId.installer.yaml"
    $manifestUri = "https://raw.githubusercontent.com/microsoft/winget-pkgs/master/manifests/$first/$publisher/$package/$version/$manifestName"
    Write-Host "  Reading the exact-version installer manifest..."
    $yaml = Get-Text $manifestUri
    $urls = @([regex]::Matches($yaml, '(?m)^\s*InstallerUrl:\s*(?<u>\S+)') | ForEach-Object {
        $_.Groups['u'].Value.Trim('"', "'")
    } | Where-Object { $_ -match [regex]::Escape($name) })
    if (-not $urls) { throw "The exact WinGet manifest has no URL for $name" }
    $manifestUriValue = [Uri]$urls[0]
    $permanentUri = $manifestUriValue.GetLeftPart([UriPartial]::Path)
    $mirrorUris = New-Object System.Collections.Generic.List[string]
    [void]$mirrorUris.Add($permanentUri)
    foreach ($mirror in @('us1-dl','us3-dl','uk1-dl')) {
        $candidate = "https://${mirror}.techpowerup.com$($manifestUriValue.AbsolutePath)"
        if (-not $mirrorUris.Contains($candidate)) { [void]$mirrorUris.Add($candidate) }
    }

    # The query string in WinGet is short-lived. The same official CDN path
    # without that token is intended for package-manager downloads.
    return [pscustomobject]@{
        Uri=$permanentUri
        FileName=$name
        TechPowerUpPage=$PageUri
        TechPowerUpPattern=$FileRegex
        TechPowerUpMirrors=$mirrorUris.ToArray()
        TechPowerUpPackageId=$PackageId
        TechPowerUpVersion=$version
    }
}

function Resolve-TechPowerUpInteractive([string]$PageUri, [string]$FileRegex) {
    Write-Host "  Opening the TechPowerUp download session..."
    $client = New-WebClient 30
    try {
        $pageResponse = $client.GetAsync($PageUri).GetAwaiter().GetResult()
        try {
            [void]$pageResponse.EnsureSuccessStatusCode()
            $html = $pageResponse.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        } finally { $pageResponse.Dispose() }
        $name = Get-LatestMatchingFileName $html $FileRegex
        if (-not $name) { throw "The current file name was not found on TechPowerUp: $PageUri" }

        $escapedName = [regex]::Escape($name)
        $idPattern = '(?is)<div\s+class=["'']filename["''][^>]*>\s*' +
            $escapedName +
            '\s*</div>.*?<form[^>]*download-version-form[^>]*>.*?<input[^>]*name=["'']id["''][^>]*value=["''](?<id>[0-9]+)'
        $versionMatch = [regex]::Match($html, $idPattern)
        if (-not $versionMatch.Success) {
            throw "The current TechPowerUp version id was not found: $name"
        }
        $versionId = $versionMatch.Groups['id'].Value

        # First POST selects the current version and returns the live mirror list.
        $selectContent = [Net.Http.StringContent]::new("id=$versionId", [Text.Encoding]::UTF8, 'application/x-www-form-urlencoded')
        $mirrorResponse = $client.PostAsync($PageUri, $selectContent).GetAwaiter().GetResult()
        try {
            [void]$mirrorResponse.EnsureSuccessStatusCode()
            $mirrorHtml = $mirrorResponse.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        } finally {
            $mirrorResponse.Dispose()
            $selectContent.Dispose()
        }
        $serverIds = @(
            [regex]::Matches(
                $mirrorHtml,
                '(?is)(?:button|input)[^>]*name=["'']server_id["''][^>]*value=["''](?<id>[0-9]+)'
            ) | ForEach-Object { $_.Groups['id'].Value } | Select-Object -Unique
        )
        if (-not $serverIds) { throw 'TechPowerUp returned no live download mirrors.' }

        Write-Host "  Requesting a fresh mirror URL..."
        foreach ($serverId in @($serverIds | Select-Object -First 8)) {
            $request = $null
            $response = $null
            try {
                $request = [Net.Http.HttpRequestMessage]::new(
                    [Net.Http.HttpMethod]::Post,
                    $PageUri
                )
                $request.Headers.Referrer = [Uri]$PageUri
                [void]$request.Headers.TryAddWithoutValidation('Origin', 'https://www.techpowerup.com')
                $body = "id=$versionId&server_id=$serverId"
                $request.Content = [Net.Http.StringContent]::new(
                    $body,
                    [Text.Encoding]::UTF8,
                    'application/x-www-form-urlencoded'
                )
                $response = $client.SendAsync(
                    $request,
                    [Net.Http.HttpCompletionOption]::ResponseHeadersRead
                ).GetAwaiter().GetResult()
                [void]$response.EnsureSuccessStatusCode()
                $type = ''
                if ($response.Content.Headers.ContentType) {
                    $type = [string]$response.Content.Headers.ContentType.MediaType
                }
                if ($type -match 'text/html') {
                    throw 'TechPowerUp returned HTML instead of the requested file.'
                }
                $resolvedName = Get-FileNameFromResponse $response $PageUri
                if (-not $resolvedName) { $resolvedName = $name }
                return [pscustomobject]@{ Uri=[string]$response.RequestMessage.RequestUri; FileName=$resolvedName }
            }
            catch {
                Write-Verbose "TechPowerUp server $serverId failed: $($_.Exception.Message)"
            }
            finally {
                if ($response) { $response.Dispose() }
                if ($request) { $request.Dispose() }
            }
        }

        throw 'No TechPowerUp mirror returned a file.'
    } finally { $client.Dispose() }
}

function Resolve-NvidiaDriver {
    # Use a current GeForce product only as a catalog key. The installed GPU
    # is intentionally not inspected: this item downloads a generic package.
    $psid = '98'
    $pfid = '942'
    $osid = '135'

    Write-Host "  Querying the official NVIDIA Game Ready service..."
    $query = 'https://gfwsl.geforce.com/services_toolkit/services/com/nvidia/services/AjaxDriverService.php'
    $query += "?func=DriverManualLookup&psid=$psid&pfid=$pfid&osID=$osid&languageCode=1033"
    $query += '&beta=0&isWHQL=1&dltype=-1&dch=1&upCRD=0&qnf=0&sort1=0&numberOfResults=1'
    $driverData = Get-Text $query 60 | ConvertFrom-Json
    if ([string]$driverData.Success -ne '1' -or -not $driverData.IDS) {
        throw 'NVIDIA returned no generic Game Ready driver.'
    }
    $info = $driverData.IDS[0].downloadInfo
    $version = [string]$info.Version
    $uri = [Net.WebUtility]::UrlDecode([string]$info.DownloadURL)
    if ($version -notmatch '^[0-9]{3}\.[0-9]{2}$' -or $uri -notmatch '^https://.*\.exe(?:\?|$)') {
        throw 'NVIDIA returned incomplete driver metadata.'
    }
    $name = [Uri]::UnescapeDataString([IO.Path]::GetFileName(([Uri]$uri).AbsolutePath))
    Write-Host "  Latest generic Game Ready version: $version"
    return [pscustomobject]@{ Uri=$uri; FileName=$name }
}

function Resolve-WagnardDdu([string]$PageUri) {
    Write-Host "  Reading the current DDU version from TechPowerUp..."
    $html = Get-Text $PageUri
    $name = Get-LatestMatchingFileName $html '(?i)DDU(?:%20|[ ._-])*v?[0-9]+(?:\.[0-9]+){3}(?:_setup)?\.exe'
    if (-not $name) { throw 'The current DDU file name was not found.' }
    $version = [regex]::Match($name, '[0-9]+(?:\.[0-9]+){3}').Value
    $name = "DDU v$version.exe"
    $uri = "https://download.wagnardsoft.com/DDU/$([Uri]::EscapeDataString($name))"
    $asset = Test-AssetUrl $uri $name
    if (-not $asset) { throw "The official DDU URL did not return an executable: $uri" }
    return $asset
}

function Resolve-AmdChipset([string]$PageUri) {
    Write-Host "  Reading the current chipset package from TechPowerUp..."
    $html = Get-Text $PageUri
    $name = Get-LatestMatchingFileName $html '(?i)amd_chipset_software_[0-9.]+\.exe'
    if (-not $name) { throw 'The current AMD chipset package name was not found.' }
    $uri = "https://drivers.amd.com/drivers/$name"
    $asset = Test-AssetUrl $uri $name
    if (-not $asset) { throw "The official AMD URL did not return the chipset package: $uri" }
    return $asset
}

function Resolve-FocusriteControl2([string]$ProductPage, [string]$ReleaseNotesPage) {
    Write-Host "  Reading the current Focusrite Control 2 release..."
    try {
        $releaseHtml = Get-Text $ReleaseNotesPage 20
        $versions = @([regex]::Matches($releaseHtml, '(?<![0-9.])1\.[0-9]{2,5}\.[0-9]+(?![0-9.])') |
            ForEach-Object { $_.Value } | Select-Object -Unique)
        $version = $versions | Sort-Object {
            try { [version]$_ } catch { [version]'0.0' }
        } -Descending | Select-Object -First 1
        if ($version) {
            Write-Host "  Current release-notes version: $version"
            $base = 'https://fael-downloads-prod.focusrite.com/customer/prod/downloads'
            $fileNames = @(
                "focusrite.control.2-$version.0.exe",
                "focusrite.control.2-$version.exe",
                "focusrite-control-2-$version.exe"
            ) | Select-Object -Unique
            foreach ($fileName in $fileNames) {
                $asset = Test-AssetUrl "$base/$fileName" $fileName
                if ($asset) { return $asset }
            }
            Write-Verbose "No official CDN naming variant returned Focusrite Control 2 $version."
        }
    } catch {
        Write-Verbose "Could not resolve Focusrite Control 2 from release notes: $($_.Exception.Message)"
    }

    Write-Host "  Falling back to the Scarlett Solo 3rd Gen download page..."
    return Resolve-PageAsset $ProductPage '(?i)focusrite[._ -]*control[._ -]*2.*\.exe(?:\?|$)'
}

function Resolve-Direct([string]$Uri, [string]$FallbackName) {
    $asset = Test-AssetUrl $Uri $FallbackName
    if (-not $asset) { throw "The official URL did not return an installer: $Uri" }
    if (-not $asset.FileName) { $asset.FileName = $FallbackName }
    return $asset
}

function Resolve-Asset($Item) {
    switch ($Item.Provider) {
        'Direct' { Resolve-Direct $Item.Source $Item.FileName }
        'GitHub' { Resolve-GitHubRelease $Item.Source $Item.Pattern }
        'Winget' { Resolve-WingetManifest $Item.Source $Item.Pattern }
        'Nvidia' { Resolve-NvidiaDriver }
        'TpuManifest' { Resolve-TechPowerUpManifest $Item.Source $Item.ManifestId $Item.Pattern }
        'TechPowerUp' { Resolve-TechPowerUpInteractive $Item.Source $Item.Pattern }
        'DDU'    { Resolve-WagnardDdu $Item.Source }
        'AMD'    { Resolve-AmdChipset $Item.Source }
        'Focusrite2' { Resolve-FocusriteControl2 $Item.Source $Item.ReleaseNotes }
        'Page'   { Resolve-PageAsset $Item.Source $Item.Pattern }
        default  { throw "Unknown provider: $($Item.Provider)" }
    }
}

function Get-SafeFileName([string]$Name) {
    foreach ($char in [IO.Path]::GetInvalidFileNameChars()) { $Name = $Name.Replace([string]$char, '_') }
    return $Name
}

function Save-ResponseStream(
    $Response,
    [string]$PartialPath,
    [int]$TimeoutSec,
    [int]$ReadTimeoutSec,
    [string]$Label,
    [switch]$Append,
    [int64]$InitialBytes = 0
) {
    $input = $null
    $output = $null

    try {
        $contentLength = [int64]0
        if ($Response.Content.Headers.ContentLength) {
            $contentLength = [int64]$Response.Content.Headers.ContentLength
        }

        $input = $Response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $fileMode = if ($Append) { [IO.FileMode]::Append } else { [IO.FileMode]::Create }
        $output = [IO.File]::Open($PartialPath, $fileMode, [IO.FileAccess]::Write, [IO.FileShare]::None)

        $buffer = New-Object -TypeName byte[] -ArgumentList (1024 * 1024)
        $totalLength = [int64]0
        if ($contentLength -gt 0) { $totalLength = $InitialBytes + $contentLength }
        $downloaded = $InitialBytes
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $lastReport = [DateTime]::UtcNow

        while ($true) {
            if ($clock.Elapsed.TotalSeconds -gt $TimeoutSec) {
                throw "Download exceeded timeout of ${TimeoutSec} seconds."
            }

            $cts = [Threading.CancellationTokenSource]::new($ReadTimeoutSec * 1000)
            try {
                $readTask = $input.ReadAsync($buffer, 0, $buffer.Length, $cts.Token)
                if (-not $readTask.Wait($ReadTimeoutSec * 1000)) {
                    $cts.Cancel()
                    throw "No data received for ${ReadTimeoutSec} seconds."
                }
                $read = $readTask.GetAwaiter().GetResult()
            }
            finally {
                $cts.Dispose()
            }

            if ($read -le 0) { break }

            $output.Write($buffer, 0, $read)
            $downloaded += $read

            if (([DateTime]::UtcNow - $lastReport).TotalSeconds -ge 5) {
                $rate = 0
                if ($clock.Elapsed.TotalSeconds -gt 0) {
                    $rate = $downloaded / 1MB / $clock.Elapsed.TotalSeconds
                }

                if ($totalLength -gt 0) {
                    $percent = [Math]::Round(($downloaded * 100.0) / $totalLength, 1)
                    Write-Host ("    {0}: {1:N1}% ({2:N1} MiB, {3:N2} MiB/s)" -f $Label, $percent, ($downloaded / 1MB), $rate)
                }
                else {
                    Write-Host ("    {0}: {1:N1} MiB ({2:N2} MiB/s)" -f $Label, ($downloaded / 1MB), $rate)
                }

                $lastReport = [DateTime]::UtcNow
            }
        }

        $output.Flush()
        if ($downloaded -eq 0) { throw 'Downloaded file is empty.' }
        if ($totalLength -gt 0 -and $downloaded -lt $totalLength) {
            throw "Download ended early: received $downloaded of $totalLength bytes."
        }
        Write-Host ("    {0}: completed ({1:N1} MiB)" -f $Label, ($downloaded / 1MB))
    }
    finally {
        if ($output) { $output.Dispose() }
        if ($input) { $input.Dispose() }
    }
}

function Save-HttpAsset(
    [string]$Uri,
    [string]$Referrer,
    [string]$PartialPath,
    [int]$TimeoutSec = $script:DownloadTimeoutSec,
    [int]$Retries = $script:RetryCount,
    [int]$ReadTimeoutSec = $script:ReadTimeoutSec
) {
    $parent = [IO.Path]::GetDirectoryName($PartialPath)

    if ($parent) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }

    for ($attempt = 1; $attempt -le $Retries; $attempt++) {
        $existingBytes = [int64]0
        if (Test-Path -LiteralPath $PartialPath) {
            $existingBytes = [int64](Get-Item -LiteralPath $PartialPath).Length
        }

        # Use a short header timeout; the stream itself has a separate idle timeout.
        $client = New-WebClient ([Math]::Min($TimeoutSec, $ReadTimeoutSec))
        $request = $null
        $response = $null
        $status = 0
        $contentRejected = $false
        $rangeAccepted = $false
        $startBytes = [int64]0

        try {
            if ($Referrer) {
                $client.DefaultRequestHeaders.Referrer = [Uri]$Referrer
            }
            else {
                Set-DownloadReferrer $client $Uri
            }

            $request = [Net.Http.HttpRequestMessage]::new(
                [Net.Http.HttpMethod]::Get,
                $Uri
            )
            if ($existingBytes -gt 0) {
                [void]$request.Headers.TryAddWithoutValidation('Range', "bytes=$existingBytes-")
            }

            $response = $client.SendAsync(
                $request,
                [Net.Http.HttpCompletionOption]::ResponseHeadersRead
            ).GetAwaiter().GetResult()

            $status = [int]$response.StatusCode

            if (-not $response.IsSuccessStatusCode) {
                throw "HTTP $status $($response.ReasonPhrase)"
            }

            $type = ''
            if ($response.Content.Headers.ContentType) {
                $type = [string]$response.Content.Headers.ContentType.MediaType
            }

            if ($type -match '(?i)text/html') {
                $contentRejected = $true
                throw "Server returned HTML instead of a file: $type"
            }

            if ($existingBytes -gt 0 -and $status -eq 206) {
                $contentRange = $response.Content.Headers.ContentRange
                if ($contentRange -and $contentRange.From -ne $existingBytes) {
                    throw "Server returned an unexpected resume offset: $($contentRange.From), expected $existingBytes."
                }
                $rangeAccepted = $true
                $startBytes = $existingBytes
            }

            Save-ResponseStream -Response $response -PartialPath $PartialPath `
                -TimeoutSec $TimeoutSec -ReadTimeoutSec $ReadTimeoutSec `
                -Label ([IO.Path]::GetFileName($PartialPath)) `
                -Append:$rangeAccepted -InitialBytes $startBytes

            return
        }
        catch {
            $transient = (
                -not $contentRejected -and
                (
                    $status -eq 0 -or
                    ($status -ge 200 -and $status -lt 300) -or
                    $status -in @(408, 429) -or
                    $status -ge 500
                )
            )

            if (-not $transient -or $attempt -ge $Retries) {
                throw
            }

            $delay = [Math]::Min(30, [int][Math]::Pow(2, $attempt))

            Write-Warning (
                "Download failed; retrying in $delay seconds. " +
                "Attempt $attempt of ${Retries}: $($_.Exception.Message)"
            )

            Start-Sleep -Seconds $delay
        }
        finally {
            if ($response) { $response.Dispose() }
            if ($request) { $request.Dispose() }
            $client.Dispose()
        }
    }
}

function Save-WinGetPackage([string]$PackageId, [string]$Version, [string]$ExpectedName, [string]$PartialPath) {
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    if (-not $winget) { throw 'winget.exe is not available.' }

    $parent = [IO.Path]::GetDirectoryName($PartialPath)
    $tempDirectory = Join-Path $parent ('.winget-download-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tempDirectory -Force | Out-Null
    try {
        $arguments = @(
            'download', '--id', $PackageId, '--exact', '--version', $Version,
            '--source', 'winget', '--download-directory', $tempDirectory,
            '--skip-dependencies', '--accept-source-agreements',
            '--accept-package-agreements', '--disable-interactivity'
        )
        $oldErrorPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $wingetOutput = @(& $winget.Source @arguments 2>&1)
            $exitCode = $LASTEXITCODE
        } finally { $ErrorActionPreference = $oldErrorPreference }

        foreach ($line in $wingetOutput) {
            $text = ([string]$line).Trim()
            if ($text) { Write-Host "    $text" -ForegroundColor DarkGray }
        }
        if ($exitCode -ne 0) { throw "WinGet exited with code $exitCode." }

        $download = Get-ChildItem -LiteralPath $tempDirectory -File -Recurse | Where-Object {
            $_.Name -eq $ExpectedName
        } | Select-Object -First 1
        if (-not $download) {
            $extension = [IO.Path]::GetExtension($ExpectedName)
            $download = Get-ChildItem -LiteralPath $tempDirectory -File -Recurse | Where-Object {
                $_.Extension -eq $extension
            } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        }
        if (-not $download) { throw 'WinGet reported success but no installer was created.' }
        Move-Item -LiteralPath $download.FullName -Destination $PartialPath -Force
    } finally {
        if (Test-Path -LiteralPath $tempDirectory) {
            Remove-Item -LiteralPath $tempDirectory -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Save-TechPowerUpAsset([string]$PackageId, [string]$Version, [string]$ExpectedName, [string[]]$MirrorUris, [string]$PageUri, [string]$FileRegex, [string]$PartialPath) {
    $failures = New-Object System.Collections.Generic.List[string]
    if ($script:UseWinGet -and (Get-Command winget.exe -ErrorAction SilentlyContinue)) {
        Write-Host "  Trying WinGet..."
        try {
            Save-WinGetPackage $PackageId $Version $ExpectedName $PartialPath
            return
        }
        catch {
            [void]$failures.Add("WinGet: $($_.Exception.Message)")
            Write-Verbose "WinGet download failed: $($_.Exception.Message)"
        }
    }

    Write-Host "  Opening a live TechPowerUp download session..."
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseCookies = $true
    $handler.CookieContainer = [Net.CookieContainer]::new()
    $handler.AllowAutoRedirect = $true
    $handler.AutomaticDecompression =
        [Net.DecompressionMethods]::GZip -bor
        [Net.DecompressionMethods]::Deflate
    $client = [Net.Http.HttpClient]::new($handler)
    # Page and form requests need a bounded header timeout. The file stream
    # is handled separately by Save-ResponseStream.
    $client.Timeout = [TimeSpan]::FromSeconds([Math]::Min(120, $script:ReadTimeoutSec))
    $client.DefaultRequestHeaders.UserAgent.ParseAdd($script:UserAgent)
    $client.DefaultRequestHeaders.AcceptLanguage.ParseAdd('en-US,en;q=0.9')
    try {
        $pageResponse = $client.GetAsync($PageUri).GetAwaiter().GetResult()
        try {
            [void]$pageResponse.EnsureSuccessStatusCode()
            $html = $pageResponse.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        } finally { $pageResponse.Dispose() }
        $name = Get-LatestMatchingFileName $html $FileRegex
        if (-not $name) { throw "The current TechPowerUp file name was not found: $PageUri" }

        $escapedName = [regex]::Escape($name)
        $idPattern = '(?is)<div\s+class=["'']filename["''][^>]*>\s*' +
            $escapedName +
            '\s*</div>.*?<form[^>]*download-version-form[^>]*>.*?<input[^>]*name=["'']id["''][^>]*value=["''](?<id>[0-9]+)'
        $versionMatch = [regex]::Match($html, $idPattern)
        if (-not $versionMatch.Success) {
            throw "The current TechPowerUp version id was not found: $name"
        }
        $versionId = $versionMatch.Groups['id'].Value

        $selectContent = [Net.Http.StringContent]::new(
            "id=$versionId",
            [Text.Encoding]::UTF8,
            'application/x-www-form-urlencoded'
        )
        $mirrorResponse = $client.PostAsync($PageUri, $selectContent).GetAwaiter().GetResult()
        try {
            [void]$mirrorResponse.EnsureSuccessStatusCode()
            $mirrorHtml = $mirrorResponse.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        } finally {
            $mirrorResponse.Dispose()
            $selectContent.Dispose()
        }
        $serverIds = @(
            [regex]::Matches(
                $mirrorHtml,
                '(?is)(?:button|input)[^>]*name=["'']server_id["''][^>]*value=["''](?<id>[0-9]+)'
            ) | ForEach-Object { $_.Groups['id'].Value } | Select-Object -Unique
        )
        if (-not $serverIds) { throw 'TechPowerUp returned no live mirrors.' }

        foreach ($serverId in @($serverIds | Select-Object -First 8)) {
            $downloadRequest = $null
            $downloadResponse = $null
            try {
                $downloadRequest = [Net.Http.HttpRequestMessage]::new(
                    [Net.Http.HttpMethod]::Post,
                    $PageUri
                )
                $downloadRequest.Headers.Referrer = [Uri]$PageUri
                [void]$downloadRequest.Headers.TryAddWithoutValidation('Origin', 'https://www.techpowerup.com')
                [void]$downloadRequest.Headers.TryAddWithoutValidation('Upgrade-Insecure-Requests', '1')
                $body = "id=$versionId&server_id=$serverId"
                $downloadRequest.Content = [Net.Http.StringContent]::new(
                    $body,
                    [Text.Encoding]::UTF8,
                    'application/x-www-form-urlencoded'
                )

                $downloadResponse = $client.SendAsync(
                    $downloadRequest,
                    [Net.Http.HttpCompletionOption]::ResponseHeadersRead
                ).GetAwaiter().GetResult()

                [void]$downloadResponse.EnsureSuccessStatusCode()
                $type = ''
                if ($downloadResponse.Content.Headers.ContentType) {
                    $type = [string]$downloadResponse.Content.Headers.ContentType.MediaType
                }
                if ($type -match 'text/html') {
                    throw 'TechPowerUp returned HTML instead of a file.'
                }

                Save-ResponseStream $downloadResponse $PartialPath $script:DownloadTimeoutSec $script:ReadTimeoutSec $name
                return
            }
            catch {
                if (Test-Path -LiteralPath $PartialPath) {
                    Remove-Item -LiteralPath $PartialPath -Force -ErrorAction SilentlyContinue
                }
                [void]$failures.Add("server ${serverId}: $($_.Exception.Message)")
                Write-Verbose "TechPowerUp server $serverId failed: $($_.Exception.Message)"
            }
            finally {
                if ($downloadResponse) { $downloadResponse.Dispose() }
                if ($downloadRequest) { $downloadRequest.Dispose() }
            }
        }

        throw 'No TechPowerUp mirror completed the download.'
    } catch {
        [void]$failures.Add("live session: $($_.Exception.Message)")
        throw "TechPowerUp download failed. $($failures -join ' | ')"
    } finally { $client.Dispose(); $handler.Dispose() }
}

function Save-Asset($Asset, [string]$Path) {
    $partial = "$Path.partial"

    if ((Test-Path -LiteralPath $partial) -and -not $KeepPartialFiles) {
        Remove-Item -LiteralPath $partial -Force
    }

    try {
        if ($Asset.PSObject.Properties['TechPowerUpPage']) {
            Save-TechPowerUpAsset $Asset.TechPowerUpPackageId $Asset.TechPowerUpVersion $Asset.FileName $Asset.TechPowerUpMirrors $Asset.TechPowerUpPage $Asset.TechPowerUpPattern $partial
        }
        else {
            Save-HttpAsset ([string]$Asset.Uri) $null $partial
        }

        Move-Item -LiteralPath $partial -Destination $Path -Force
    }
    finally {
        if (-not $KeepPartialFiles -and (Test-Path -LiteralPath $partial)) {
            Remove-Item -LiteralPath $partial -Force
        }
    }
}

$catalog = @(
    [pscustomobject]@{ Name='NVCleanstall'; Provider='TpuManifest'; Source='https://www.techpowerup.com/download/techpowerup-nvcleanstall/'; ManifestId='TechPowerUp.NVCleanstall'; Pattern='(?i)NVCleanstall_[0-9.]+\.exe'; FileName=$null },
    [pscustomobject]@{ Name='NVIDIA GeForce Driver'; Provider='Nvidia'; Source='https://www.nvidia.com/en-us/drivers/'; Pattern='(?i)desktop-win10-win11-64bit.*\.exe'; FileName=$null },
    [pscustomobject]@{ Name='Visual C++ Runtimes All-in-One'; Provider='GitHub'; Source='abbodi1406/vcredist'; Pattern='(?i)VisualCppRedist_AIO_x86_x64\.exe$'; FileName=$null },
    [pscustomobject]@{ Name='Display Driver Uninstaller (DDU)'; Provider='DDU'; Source='https://www.techpowerup.com/download/display-driver-uninstaller-ddu/'; Pattern='(?i)(ddu|display.driver.uninstaller).*\.(exe|zip)'; FileName=$null },
    [pscustomobject]@{ Name='AMD Ryzen Chipset Drivers'; Provider='AMD'; Source='https://www.techpowerup.com/download/amd-ryzen-chipset-drivers/'; Pattern='(?i)amd.*chipset.*\.exe'; FileName=$null },
    [pscustomobject]@{ Name='ZenTimings'; Provider='GitHub'; Source='irusanov/ZenTimings'; Pattern='(?i)zentimings.*\.zip$'; FileName=$null },
    [pscustomobject]@{ Name='GPU-Z'; Provider='TpuManifest'; Source='https://www.techpowerup.com/download/techpowerup-gpu-z/'; ManifestId='TechPowerUp.GPU-Z'; Pattern='(?i)GPU-Z\.[0-9.]+\.exe'; FileName=$null },
    [pscustomobject]@{ Name='NVIDIA Profile Inspector'; Provider='GitHub'; Source='Orbmu2k/nvidiaProfileInspector'; Pattern='(?i)nvidiaprofileinspector.*\.zip$'; FileName=$null },
    [pscustomobject]@{ Name='Fan Control'; Provider='GitHub'; Source='Rem0o/FanControl.Releases'; Pattern='(?i)^FanControl_[0-9]+_net_4_8_Installer\.exe$'; FileName=$null },
    [pscustomobject]@{ Name='Focusrite Control 2 (Scarlett Solo 3rd Gen)'; Provider='Focusrite2'; Source='https://downloads.focusrite.com/focusrite/scarlett-3rd-gen/scarlett-solo-3rd-gen'; ReleaseNotes='https://support.focusrite.com/hc/en-gb/articles/13289679039378-Focusrite-Control-2-Release-Notes'; Pattern='(?i)focusrite[._ -]*control[._ -]*2.*\.exe(?:\?|$)'; FileName=$null },
    [pscustomobject]@{ Name='L-Connect 3 x OpenRGB (Beta)'; Provider='Page'; Source='https://lian-li.com/l-connect-3-x-openrgb/'; Pattern='(?i)l-connect(?:%20|[ ._-])*3.*openrgb.*\.exe(?:\?|$)'; FileName=$null },
    [pscustomobject]@{ Name='Flydigi Game Center'; Provider='Page'; Source='https://shops.flydigi.com/pages/game-center'; Pattern='(?i)(flydigi|game.center|space).*\.exe'; FileName=$null },
    [pscustomobject]@{ Name='Discord'; Provider='Direct'; Source='https://discord.com/api/download?platform=win'; Pattern=$null; FileName='DiscordSetup.exe' },
    [pscustomobject]@{ Name='Steam'; Provider='Direct'; Source='https://cdn.akamai.steamstatic.com/client/installer/SteamSetup.exe'; Pattern=$null; FileName='SteamSetup.exe' },
    [pscustomobject]@{ Name='Telegram Desktop'; Provider='Direct'; Source='https://telegram.org/dl/desktop/win64'; Pattern=$null; FileName='tsetup-x64.exe' },
    [pscustomobject]@{ Name='7-Zip'; Provider='GitHub'; Source='ip7z/7zip'; Pattern='(?i)7z[0-9]+-x64\.exe$'; FileName=$null },
    [pscustomobject]@{ Name='Autoruns'; Provider='Direct'; Source='https://download.sysinternals.com/files/Autoruns.zip'; Pattern=$null; FileName='Autoruns.zip' }
)

if ($List) {
    $catalog | Select-Object Name, Provider, Source | Format-Table -AutoSize
    return
}

$selected = @($catalog | Where-Object {
    $name = $_.Name
    @($Include | Where-Object { $name -like $_ }).Count -gt 0
})
if (-not $selected) { throw 'No item matched -Include. Use -List to view item names.' }

if (-not $ResolveOnly) { New-Item -ItemType Directory -Path $Destination -Force | Out-Null }
$results = foreach ($item in $selected) {
    Write-Host "[$($item.Name)] Resolving the latest official URL..." -ForegroundColor Cyan
    try {
        $asset = Resolve-Asset $item
        $fileName = Get-SafeFileName $asset.FileName
        if (-not $fileName) { throw 'The server did not provide a file name.' }
        if ($ResolveOnly) {
            [pscustomobject]@{ Name=$item.Name; Status='OK'; File=$fileName; Uri=$asset.Uri; SHA256=$null; Signature=$null }
            continue
        }
        $path = Join-Path $Destination $fileName
        if ((Test-Path -LiteralPath $path) -and -not $Force) {
            Write-Host "  Already present: $fileName (use -Force to replace)" -ForegroundColor Yellow
        } else {
            Write-Host "  Downloading: $fileName"
            Save-Asset $asset $path
        }
        $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
        $signature = $null
        if ([IO.Path]::GetExtension($path) -in @('.exe','.msi')) {
            $signature = (Get-AuthenticodeSignature -LiteralPath $path).Status.ToString()
            if ($signature -notin @('Valid','NotSigned')) { Write-Warning "${fileName}: signature status is $signature" }
        }
        [pscustomobject]@{ Name=$item.Name; Status='OK'; File=$fileName; Uri=$asset.Uri; SHA256=$hash; Signature=$signature }
    } catch {
        $errorMessage = $_.Exception.Message

        Write-Warning "[$($item.Name)] $errorMessage"
        [pscustomobject]@{
            Name=$item.Name
            Status='ERROR'
            File=$null
            Uri=$item.Source
            SHA256=$null
            Signature=$null
        }
    }
}

$results | Format-Table Name, Status, File, Signature -AutoSize
if (-not $ResolveOnly) {
    $manifest = Join-Path $Destination 'download-manifest.json'
    $results | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $manifest -Encoding UTF8
    Write-Host "`nManifest: $manifest"
}
if (@($results | Where-Object {
    $_.PSObject.Properties['Status'] -and $_.Status -eq 'ERROR'
}).Count) { throw 'One or more downloads failed. Review the ERROR rows above.' }
