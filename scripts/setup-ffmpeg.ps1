[CmdletBinding()]
param(
    [ValidateSet("x64", "arm64")]
    [string]$Arch = "x64",
    [string]$Repo = "OsmiumRemote/OsmiumFFmpeg",
    [string]$Tag = "n8.1.3-osmium.1",
    [string]$Asset = "",
    [string]$Url = "",
    [switch]$SyncSdk,
    [switch]$Force,
    [switch]$SkipChecksum,
    [switch]$FallbackBtbN
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$archLower = $Arch.ToLowerInvariant()
$repoRoot = Split-Path -Parent $PSScriptRoot
$ffmpegRoot = if ($archLower -eq "arm64") {
    Join-Path $repoRoot "native\deps\ffmpeg-arm64"
} else {
    Join-Path $repoRoot "native\deps\ffmpeg"
}
$binDir = Join-Path $ffmpegRoot "bin"
$incDir = Join-Path $ffmpegRoot "include"
$libDir = Join-Path $ffmpegRoot "lib"
$licDir = Join-Path $ffmpegRoot "licenses"
$stampPath = Join-Path $ffmpegRoot ".stamp"

$requiredDlls = @("avcodec-62.dll", "avutil-60.dll", "swscale-9.dll", "swresample-6.dll")
$requiredLibs = @("avcodec.lib", "avutil.lib", "swscale.lib", "swresample.lib")
$requiredHeaders = @(
    "libavcodec\avcodec.h",
    "libavutil\avutil.h",
    "libavutil\hwcontext_d3d11va.h",
    "libswscale\swscale.h",
    "libswresample\swresample.h"
)
$defEntries = @(
    @{ Name = "avcodec";    Dll = "avcodec-62.dll";   Def = "avcodec-62.def" },
    @{ Name = "avutil";     Dll = "avutil-60.dll";    Def = "avutil-60.def" },
    @{ Name = "swscale";    Dll = "swscale-9.dll";    Def = "swscale-9.def" },
    @{ Name = "swresample"; Dll = "swresample-6.dll"; Def = "swresample-6.def" }
)

if ([string]::IsNullOrWhiteSpace($Asset)) {
    $Asset = if ($archLower -eq "arm64") {
        "osmium-ffmpeg-n8.1-winarm64-lgpl-shared.zip"
    } else {
        "osmium-ffmpeg-n8.1-win64-lgpl-shared.zip"
    }
}

$btbnFallbackUrl = if ($archLower -eq "arm64") {
    "https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-n8.1-latest-winarm64-lgpl-shared-8.1.zip"
} else {
    "https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-n8.1-latest-win64-lgpl-shared-8.1.zip"
}

if ($FallbackBtbN) {
    $downloadUrl = $btbnFallbackUrl
    $checksumUrl = ""
}
elseif (-not [string]::IsNullOrWhiteSpace($Url)) {
    $downloadUrl = $Url.Trim()
    $checksumUrl = if ($downloadUrl -match '^https://github\.com/OsmiumRemote/OsmiumFFmpeg/releases/') {
        "$downloadUrl.sha256"
    } else {
        ""
    }
}
elseif ($archLower -eq "arm64") {
    $downloadUrl = $btbnFallbackUrl
    $checksumUrl = ""
}
elseif ($Tag -eq "latest") {
    $downloadUrl = "https://github.com/$Repo/releases/latest/download/$Asset"
    $checksumUrl = "$downloadUrl.sha256"
}
else {
    $downloadUrl = "https://github.com/$Repo/releases/download/$Tag/$Asset"
    $checksumUrl = "$downloadUrl.sha256"
}

$expectedStamp = "$archLower|$downloadUrl"

function Set-FreshStampTimestamp {
    param([Parameter(Mandatory = $true)][string]$Path)

    $nowUtc = [DateTime]::UtcNow
    $scriptMtimeUtc = (Get-Item -LiteralPath $PSCommandPath).LastWriteTimeUtc
    $targetMtimeUtc = if ($scriptMtimeUtc -ge $nowUtc) { $scriptMtimeUtc.AddSeconds(1) } else { $nowUtc }
    (Get-Item -LiteralPath $Path).LastWriteTimeUtc = $targetMtimeUtc
    return $targetMtimeUtc
}

function Find-MsvcLibExe {
    $cmd = Get-Command "lib.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path $vswhere) {
        $vsPath = (& $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>$null | Select-Object -First 1)
        if ([string]::IsNullOrWhiteSpace($vsPath)) {
            $vsPath = (& $vswhere -latest -products * -property installationPath 2>$null | Select-Object -First 1)
        }
        if (-not [string]::IsNullOrWhiteSpace($vsPath)) {
            $msvcRoot = Join-Path $vsPath "VC\Tools\MSVC"
            if (Test-Path $msvcRoot) {
                $verDir = Get-ChildItem -Path $msvcRoot -Directory | Sort-Object Name -Descending | Select-Object -First 1
                if ($verDir) {
                    foreach ($rel in @("bin\Hostx64\x64\lib.exe", "bin\Hostarm64\arm64\lib.exe", "bin\Hostx86\x86\lib.exe")) {
                        $cand = Join-Path $verDir.FullName $rel
                        if (Test-Path $cand) { return $cand }
                    }
                }
            }
        }
    }
    return $null
}

$missing = @()
foreach ($dll in $requiredDlls) {
    if (-not (Test-Path (Join-Path $binDir $dll))) { $missing += "bin\$dll" }
}
foreach ($lib in $requiredLibs) {
    if (-not (Test-Path (Join-Path $libDir $lib))) { $missing += "lib\$lib" }
}
foreach ($hdr in $requiredHeaders) {
    if (-not (Test-Path (Join-Path $incDir $hdr))) { $missing += "include\$hdr" }
}

$currentStamp = ""
if (Test-Path $stampPath) {
    $rawStamp = Get-Content -Path $stampPath -Raw
    if ($null -ne $rawStamp) {
        $currentStamp = $rawStamp.Trim()
    }
}

$legacyMatch = ($archLower -eq "x64" -and $currentStamp -eq $downloadUrl)
if ($missing.Count -eq 0 -and ($currentStamp -eq $expectedStamp -or $legacyMatch) -and -not $Force) {
    if ($legacyMatch) {
        [System.IO.File]::WriteAllText($stampPath, $expectedStamp)
    }
    Set-FreshStampTimestamp -Path $stampPath | Out-Null
    Write-Host "FFmpeg SDK ($archLower) is already up to date in $ffmpegRoot ($downloadUrl)"
    exit 0
}

$tempBase = if (-not [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
    $env:RUNNER_TEMP
} else {
    [System.IO.Path]::GetTempPath()
}
$workDir = Join-Path $tempBase ("osmium-ffmpeg-setup-" + $archLower + "-" + [Guid]::NewGuid().ToString("N"))
$zipPath = Join-Path $workDir "ffmpeg-shared.zip"
$shaPath = Join-Path $workDir "ffmpeg-shared.zip.sha256"
$extractDir = Join-Path $workDir "extracted"

function Invoke-DownloadFile {
    param(
        [Parameter(Mandatory = $true)][string]$SourceUrl,
        [Parameter(Mandatory = $true)][string]$DestinationPath,
        [switch]$Optional
    )

    $curl = Get-Command "curl.exe" -ErrorAction SilentlyContinue
    if ($curl) {
        $prevEap = $ErrorActionPreference
        $hasNativePref = Test-Path Variable:\PSNativeCommandUseErrorActionPreference
        $prevNativePref = if ($hasNativePref) { $PSNativeCommandUseErrorActionPreference } else { $null }
        $ErrorActionPreference = "Continue"
        if ($hasNativePref) { $PSNativeCommandUseErrorActionPreference = $false }
        try {
            $curlArgs = @("-fSL", "--retry", "3", "--retry-delay", "5", "-o", $DestinationPath, $SourceUrl)
            if ($Optional) {
                $curlArgs = @("-fsSL", "--retry", "2", "--retry-delay", "3", "-o", $DestinationPath, $SourceUrl)
            }
            & $curl.Source @curlArgs
            $exitCode = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $prevEap
            if ($hasNativePref) { $PSNativeCommandUseErrorActionPreference = $prevNativePref }
        }

        if ($exitCode -eq 0 -and (Test-Path $DestinationPath)) {
            return $true
        }
        if ($Optional) {
            if (Test-Path $DestinationPath) { Remove-Item -Force $DestinationPath -ErrorAction SilentlyContinue }
            return $false
        }
        throw "Failed to download '$SourceUrl' (curl exit code $exitCode)"
    }

    try {
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        }
        catch { }
        Invoke-WebRequest -Uri $SourceUrl -OutFile $DestinationPath -UseBasicParsing
        return (Test-Path $DestinationPath)
    }
    catch {
        if ($Optional) {
            if (Test-Path $DestinationPath) { Remove-Item -Force $DestinationPath -ErrorAction SilentlyContinue }
            return $false
        }
        throw "Failed to download '$SourceUrl': $($_.Exception.Message)"
    }
}

New-Item -ItemType Directory -Force -Path $workDir | Out-Null

try {
    Write-Host "Downloading FFmpeg SDK ($archLower) archive from $downloadUrl"
    Invoke-DownloadFile -SourceUrl $downloadUrl -DestinationPath $zipPath | Out-Null

    if (-not $SkipChecksum -and -not [string]::IsNullOrWhiteSpace($checksumUrl)) {
        if (Invoke-DownloadFile -SourceUrl $checksumUrl -DestinationPath $shaPath -Optional) {
            $shaRaw = Get-Content -Path $shaPath -Raw
            $shaLine = if ($null -ne $shaRaw) { $shaRaw.Trim() } else { "" }
            if ($shaLine -notmatch '^([0-9a-fA-F]{64})\b') {
                throw "Invalid SHA-256 checksum file format from '$checksumUrl'"
            }
            $expectedHash = $Matches[1].ToLowerInvariant()
            $actualHash = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actualHash -ne $expectedHash) {
                throw "SHA-256 checksum mismatch! Expected $expectedHash, got $actualHash"
            }
            Write-Host "Verified SHA-256: $actualHash"
        }
        else {
            Write-Host "No companion .sha256 file found at $checksumUrl; skipping checksum verification"
        }
    }

    Expand-Archive -Path $zipPath -DestinationPath $extractDir -Force

    $sampleDll = Get-ChildItem -Path $extractDir -Filter "avcodec-62.dll" -Recurse -File | Select-Object -First 1
    if (-not $sampleDll) {
        throw "Required FFmpeg runtime DLL 'avcodec-62.dll' was not found in downloaded archive"
    }
    $srcBin = Split-Path -Parent $sampleDll.FullName
    $pkgRoot = Split-Path -Parent $srcBin
    $srcInc = Join-Path $pkgRoot "include"
    $srcLib = Join-Path $pkgRoot "lib"
    $srcLic = Join-Path $pkgRoot "LICENSE.txt"
    $srcLicensesDir = Join-Path $pkgRoot "licenses"
    $srcBuildInfo = Join-Path $pkgRoot "BUILD_INFO.txt"

    foreach ($dll in $requiredDlls) {
        if (-not (Test-Path (Join-Path $srcBin $dll))) {
            throw "Required FFmpeg runtime DLL '$dll' was not found in '$srcBin'"
        }
    }
    foreach ($lib in $requiredLibs) {
        if (-not (Test-Path (Join-Path $srcLib $lib))) {
            throw "Required FFmpeg import library '$lib' was not found in '$srcLib'"
        }
    }
    foreach ($hdr in $requiredHeaders) {
        if (-not (Test-Path (Join-Path $srcInc $hdr))) {
            throw "Required FFmpeg header '$hdr' was not found in '$srcInc'"
        }
    }

    New-Item -ItemType Directory -Force -Path $ffmpegRoot | Out-Null
    if (Test-Path $stampPath) { Remove-Item -Force $stampPath }

    foreach ($dir in @($binDir, $incDir, $libDir, $licDir)) {
        if (Test-Path $dir) { Remove-Item -Recurse -Force $dir }
    }
    New-Item -ItemType Directory -Force -Path $binDir | Out-Null

    foreach ($dll in $requiredDlls) {
        $srcDll = Get-Item -LiteralPath (Join-Path $srcBin $dll)
        Copy-Item -LiteralPath $srcDll.FullName -Destination (Join-Path $binDir $dll) -Force
        $sizeMb = [Math]::Round($srcDll.Length / 1MB, 2)
        Write-Host "Staged bin\$dll ($sizeMb MB / $($srcDll.Length) bytes)"
    }

    Copy-Item -Path $srcInc -Destination $incDir -Recurse -Force
    Write-Host "Staged SDK headers -> $incDir"

    Copy-Item -Path $srcLib -Destination $libDir -Recurse -Force
    Write-Host "Staged SDK import libraries -> $libDir"

    if ($archLower -eq "arm64") {
        $libExe = Find-MsvcLibExe
        if ($libExe) {
            foreach ($entry in $defEntries) {
                $defPath = Join-Path $libDir $entry.Def
                if (Test-Path $defPath) {
                    $outLib = Join-Path $libDir "$($entry.Name).lib"
                    $outExp = Join-Path $libDir "$($entry.Name).exp"
                    & $libExe /nologo /machine:ARM64 "/def:$defPath" "/name:$($entry.Dll)" "/out:$outLib"
                    if ($LASTEXITCODE -ne 0) {
                        throw "lib.exe failed generating ARM64 import library for $($entry.Def)"
                    }
                    if (Test-Path $outExp) { Remove-Item -Force $outExp }
                    Write-Host "Regenerated MSVC ARM64 import library -> $outLib"
                }
            }
        }
    }

    if (Test-Path $srcLic) {
        Copy-Item -LiteralPath $srcLic -Destination (Join-Path $ffmpegRoot "LICENSE.txt") -Force
    }
    if (Test-Path $srcLicensesDir) {
        Copy-Item -Path $srcLicensesDir -Destination $licDir -Recurse -Force
    }
    if (Test-Path $srcBuildInfo) {
        Copy-Item -LiteralPath $srcBuildInfo -Destination (Join-Path $ffmpegRoot "BUILD_INFO.txt") -Force
    }

    [System.IO.File]::WriteAllText($stampPath, $expectedStamp)
    $freshUtc = Set-FreshStampTimestamp -Path $stampPath
    foreach ($dir in @($binDir, $incDir, $libDir)) {
        Get-ChildItem -Path $dir -Recurse -File | ForEach-Object {
            $_.LastWriteTimeUtc = $freshUtc
        }
    }
    Write-Host "FFmpeg SDK ($archLower) ready in $ffmpegRoot"
}
finally {
    if (Test-Path $workDir) {
        Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue
    }
}
