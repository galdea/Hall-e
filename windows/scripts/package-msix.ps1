param(
    [ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [string]$Publisher = $env:MSIX_PUBLISHER,
    [string]$PackageName = $env:MSIX_PACKAGE_NAME,
    [string]$SigningCertPath = $env:MSIX_CERT_PFX,
    [string]$SigningCertPassword = $env:MSIX_CERT_PASSWORD
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (!$IsWindows) { throw 'MSIX packaging requires Windows 10/11 SDK tools (makeappx.exe).' }

$root = Split-Path $PSScriptRoot -Parent
if (!$Version) {
    [xml]$properties = Get-Content (Join-Path $root 'Directory.Build.props') -Raw
    $Version = [string]$properties.Project.PropertyGroup.Version
}
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw 'Version must be X.Y.Z.' }
$msixVersion = "$Version.0"
if ([string]::IsNullOrWhiteSpace($Publisher)) {
    $Publisher = 'CN=00000000-0000-0000-0000-000000000000'
}
if ([string]::IsNullOrWhiteSpace($PackageName)) {
    $PackageName = 'IMBA.ImbaContext'
}

$sdkBinRoot = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
$makeappx = Get-ChildItem -Path $sdkBinRoot -Filter 'makeappx.exe' -Recurse -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -like '*\x64\*' } |
    Sort-Object FullName -Descending |
    Select-Object -First 1 -ExpandProperty FullName
if (!$makeappx) { throw 'Windows 10/11 SDK (makeappx.exe x64) is required to build the MSIX package.' }

$publish = Join-Path $root 'artifacts/publish/win-x64-msix'
$staging = Join-Path $root 'artifacts/msix-stage'
$release = Join-Path $root 'artifacts/release'
if (Test-Path $publish) { Remove-Item $publish -Recurse -Force }
if (Test-Path $staging) { Remove-Item $staging -Recurse -Force }
New-Item -ItemType Directory -Force $publish, $staging, $release | Out-Null

dotnet publish (Join-Path $root 'HallE.Windows/HallE.Windows.csproj') -c Release -r win-x64 --self-contained true -p:PublishSingleFile=false -p:Version=$Version -o $publish
if ($LASTEXITCODE -ne 0) { throw 'Windows publish failed.' }

Copy-Item (Join-Path $publish '*') $staging -Recurse -Force
Copy-Item (Join-Path $root '../LICENSE') (Join-Path $staging 'LICENSE.txt')
Copy-Item (Join-Path $root 'README.md') (Join-Path $staging 'README-Windows.md')
Copy-Item (Join-Path $root 'msix/Assets') (Join-Path $staging 'Assets') -Recurse -Force

$manifestTemplate = Get-Content (Join-Path $root 'msix/AppxManifest.xml') -Raw
$manifest = $manifestTemplate.Replace('IMBA.ImbaContext', $PackageName).Replace('__MSIX_PUBLISHER__', $Publisher).Replace('__MSIX_VERSION__', $msixVersion)
[IO.File]::WriteAllText((Join-Path $staging 'AppxManifest.xml'), $manifest, [Text.UTF8Encoding]::new($false))

$msixPath = Join-Path $release "Imba-Context-$Version-windows-x64.msix"
if (Test-Path $msixPath) { Remove-Item $msixPath -Force }
& $makeappx pack /d $staging /p $msixPath /o
if ($LASTEXITCODE -ne 0) { throw 'makeappx pack failed.' }

if (![string]::IsNullOrWhiteSpace($SigningCertPath)) {
    $signtool = Get-ChildItem -Path $sdkBinRoot -Filter 'signtool.exe' -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -like '*\x64\*' } |
        Sort-Object FullName -Descending |
        Select-Object -First 1 -ExpandProperty FullName
    if (!$signtool) { throw 'signtool.exe not found in Windows SDK.' }
    $signArgs = @('sign', '/fd', 'SHA256', '/f', $SigningCertPath)
    if (![string]::IsNullOrWhiteSpace($SigningCertPassword)) {
        $signArgs += @('/p', $SigningCertPassword)
    }
    $signArgs += $msixPath
    & $signtool @signArgs
    if ($LASTEXITCODE -ne 0) { throw 'signtool failed for MSIX.' }
}

$hash = (Get-FileHash $msixPath -Algorithm SHA256).Hash.ToLowerInvariant()
[IO.File]::WriteAllText($msixPath + '.sha256', "$hash  $(Split-Path $msixPath -Leaf)`n", [Text.UTF8Encoding]::new($false))
Write-Output "Packaged Microsoft Store MSIX at $msixPath"
