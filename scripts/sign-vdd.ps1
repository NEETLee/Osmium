[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$DriverDir,
    [Parameter(Mandatory = $true)]
    [string]$SignTool,
    [Parameter(Mandatory = $true)]
    [string]$Inf2Cat,
    [Parameter(Mandatory = $true)]
    [string]$Inf2CatOs,
    [string]$Subject = "CN=Osmium Virtual Display Driver"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

[void][System.Reflection.Assembly]::LoadWithPartialName("System.Core")

$dllPath = Join-Path $DriverDir "OsmiumVdd.dll"
$catPath = Join-Path $DriverDir "osmiumvdd.cat"

$store = New-Object System.Security.Cryptography.X509Certificates.X509Store("My", "CurrentUser")
$store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
$tempPfxPath = $null
$tempPfxPass = $null
$thumbprint = $null

try {
    $existing = $store.Certificates |
        Where-Object { $_.Subject -eq $Subject -and $_.HasPrivateKey -and $_.NotAfter -gt [DateTime]::UtcNow.AddDays(30) } |
        Sort-Object NotAfter -Descending |
        Select-Object -First 1

    if ($existing) {
        $thumbprint = $existing.Thumbprint
    }
    else {
        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        try {
            $dn = New-Object System.Security.Cryptography.X509Certificates.X500DistinguishedName($Subject)
            $req = New-Object System.Security.Cryptography.X509Certificates.CertificateRequest(
                $dn,
                $rsa,
                [System.Security.Cryptography.HashAlgorithmName]::SHA256,
                [System.Security.Cryptography.RSASignaturePadding]::Pkcs1
            )
            $eku = New-Object System.Security.Cryptography.OidCollection
            [void]$eku.Add((New-Object System.Security.Cryptography.Oid("1.3.6.1.5.5.7.3.3")))
            $req.CertificateExtensions.Add(
                (New-Object System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension($eku, $false))
            )
            $req.CertificateExtensions.Add(
                (New-Object System.Security.Cryptography.X509Certificates.X509KeyUsageExtension(
                    [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature,
                    $false
                ))
            )
            $req.CertificateExtensions.Add(
                (New-Object System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension($false, $false, 0, $false))
            )
            $now = [DateTimeOffset]::UtcNow
            $cert = $req.CreateSelfSigned($now.AddDays(-1), $now.AddYears(15))
            try {
                $tempPfxPass = [Guid]::NewGuid().ToString("N")
                $pfxBytes = $cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx, $tempPfxPass)
                try {
                    $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::UserKeySet `
                        -bor [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::PersistKeySet `
                        -bor [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable
                    $persisted = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($pfxBytes, $tempPfxPass, $flags)
                    $store.Add($persisted)
                    $thumbprint = $persisted.Thumbprint
                    $persisted.Dispose()
                }
                catch {
                    $tempPfxPath = Join-Path ([System.IO.Path]::GetTempPath()) ("osmium-vdd-" + [Guid]::NewGuid().ToString("N") + ".pfx")
                    [System.IO.File]::WriteAllBytes($tempPfxPath, $pfxBytes)
                }
            }
            finally {
                $cert.Dispose()
            }
        }
        finally {
            $rsa.Dispose()
        }
    }
}
finally {
    $store.Close()
}

function Invoke-SignFile {
    param([Parameter(Mandatory = $true)][string]$FilePath)

    if (-not [string]::IsNullOrWhiteSpace($tempPfxPath)) {
        & $SignTool sign /f $tempPfxPath /p $tempPfxPass /fd SHA256 $FilePath
    }
    else {
        & $SignTool sign /s My /sha1 $thumbprint /fd SHA256 $FilePath
    }
    if ($LASTEXITCODE -ne 0) {
        throw "signtool.exe failed for $FilePath (exit code $LASTEXITCODE)"
    }
}

try {
    Invoke-SignFile -FilePath $dllPath

    & $Inf2Cat "/driver:$DriverDir" "/os:$Inf2CatOs" /uselocaltime
    if ($LASTEXITCODE -ne 0) {
        throw "Inf2Cat.exe failed for $DriverDir (exit code $LASTEXITCODE)"
    }

    Invoke-SignFile -FilePath $catPath
}
finally {
    if (-not [string]::IsNullOrWhiteSpace($tempPfxPath) -and (Test-Path $tempPfxPath)) {
        Remove-Item -Force $tempPfxPath -ErrorAction SilentlyContinue
    }
}
