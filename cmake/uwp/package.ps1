# Packages an installed LMMS UWP build into a signed .appx / .msix that can be
# installed on an Xbox in Dev Mode through the Xbox Device Portal.
#
# Run from a Visual Studio developer environment (dumpbin on PATH is optional)
# with Windows PowerShell 5.1 (needs New-SelfSignedCertificate).
#
# Signing: set UWP_SIGNING_PFX_BASE64 (+ UWP_SIGNING_PFX_PASSWORD) to reuse a
# certificate whose subject equals -Publisher. Otherwise a throwaway
# self-signed certificate is generated and its public part (.cer) is output.

[CmdletBinding()]
param(
	# Directory produced by `cmake --install build --prefix <dir>`
	[Parameter(Mandatory)][string]$InstallDir,
	# Root of the Qt 5.15 UWP kit (contains bin\, plugins\)
	[Parameter(Mandatory)][string]$QtRoot,
	# vcpkg <installed>\x64-uwp\bin directory with dependency DLLs
	[Parameter(Mandatory)][string]$VcpkgBin,
	[Parameter(Mandatory)][string]$OutDir,
	# Four-part package version
	[string]$Version = '1.0.0.0',
	[string]$PackageName = 'LMMS.Xbox.Dev',
	[string]$Publisher = 'CN=LMMS Dev'
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

function Find-SdkTool([string]$name) {
	$root = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\bin'
	$versions = Get-ChildItem $root -Directory | Where-Object { $_.Name -match '^10\.\d+\.\d+\.\d+$' } |
		Sort-Object { [version]$_.Name } -Descending
	foreach ($v in $versions) {
		$candidate = Join-Path $v.FullName "x64\$name"
		if (Test-Path $candidate) { return $candidate }
	}
	throw "$name not found in the Windows SDK"
}

function Get-AppxIdentityVersion([string]$appx) {
	Add-Type -AssemblyName System.IO.Compression.FileSystem
	$zip = [IO.Compression.ZipFile]::OpenRead($appx)
	try {
		$entry = $zip.GetEntry('AppxManifest.xml')
		$reader = New-Object IO.StreamReader($entry.Open())
		try { [xml]$m = $reader.ReadToEnd() } finally { $reader.Dispose() }
		return $m.Package.Identity.Version
	} finally { $zip.Dispose() }
}

$makeappx = Find-SdkTool 'makeappx.exe'
$signtool = Find-SdkTool 'signtool.exe'

$OutDir = [IO.Path]::GetFullPath($OutDir)
$layout = Join-Path $OutDir 'layout'
if (Test-Path $layout) { Remove-Item $layout -Recurse -Force }
New-Item -ItemType Directory -Force -Path $layout | Out-Null

# --- 1. Start from the installed tree (lmms.exe at the root, plugins\, data\) ---
Copy-Item (Join-Path $InstallDir '*') $layout -Recurse -Force
if (-not (Test-Path (Join-Path $layout 'lmms.exe'))) {
	throw "lmms.exe is not at the root of $InstallDir"
}

# --- 2. Qt runtime ---
$windeployqt = Join-Path $QtRoot 'bin\windeployqt.exe'
if (Test-Path $windeployqt) {
	& $windeployqt --release --no-translations --no-compiler-runtime --no-opengl-sw --no-angle `
		--dir $layout (Join-Path $layout 'lmms.exe')
	if ($LASTEXITCODE -ne 0) { Write-Warning "windeployqt exited with $LASTEXITCODE, falling back to manual copy" }
}
foreach ($n in 'Qt5Core', 'Qt5Gui', 'Qt5Widgets', 'Qt5Xml', 'Qt5Svg') {
	$dst = Join-Path $layout "$n.dll"
	if (-not (Test-Path $dst)) { Copy-Item (Join-Path $QtRoot "bin\$n.dll") $dst }
}
foreach ($p in @(@('platforms', 'qwinrt.dll'), @('imageformats', 'qsvg.dll'), @('iconengines', 'qsvgicon.dll'))) {
	$dst = Join-Path $layout (Join-Path $p[0] $p[1])
	if (-not (Test-Path $dst)) {
		New-Item -ItemType Directory -Force -Path (Split-Path $dst) | Out-Null
		Copy-Item (Join-Path $QtRoot (Join-Path 'plugins' (Join-Path $p[0] $p[1]))) $dst
	}
}
if (-not (Test-Path (Join-Path $layout 'platforms\qwinrt.dll'))) {
	throw 'Qt platform plugin platforms\qwinrt.dll is missing from the package layout'
}

# --- 3. vcpkg dependency DLLs ---
if (Test-Path $VcpkgBin) {
	Get-ChildItem $VcpkgBin -Filter '*.dll' | Copy-Item -Destination $layout -Force
} else {
	Write-Warning "vcpkg bin directory $VcpkgBin not found; no dependency DLLs were added"
}

# --- 4. Report DLL dependencies that are neither packaged nor provided by the OS ---
$dumpbin = Get-Command dumpbin.exe -ErrorAction SilentlyContinue
if ($dumpbin) {
	$have = @{}
	Get-ChildItem $layout -Recurse -Filter '*.dll' | ForEach-Object { $have[$_.Name.ToLower()] = $true }
	$missing = @{}
	Get-ChildItem $layout -Recurse -Include '*.dll', '*.exe' | ForEach-Object {
		$file = $_
		& $dumpbin.Source /nologo /dependents $file.FullName | ForEach-Object {
			if ($_ -match '^\s+(\S+\.dll)\s*$') {
				$dep = $Matches[1].ToLower()
				if (-not $have[$dep] -and $dep -notmatch '^(api|ext)-ms-' -and
					-not (Test-Path (Join-Path $env:windir "System32\$dep"))) {
					$missing[$dep] = $file.Name
				}
			}
		}
	}
	foreach ($k in $missing.Keys) { Write-Warning "Unresolved dependency $k (needed by $($missing[$k]))" }
}

# --- 5. VCLibs framework package (C++ runtime for UWP) ---
$vclibs = $null
$sdkRoot = Join-Path ${env:ProgramFiles(x86)} 'Microsoft SDKs\Windows Kits\10\ExtensionSDKs\Microsoft.VCLibs'
if (Test-Path $sdkRoot) {
	$vclibs = Get-ChildItem $sdkRoot -Recurse -Filter 'Microsoft.VCLibs.x64.14.00.appx' |
		Where-Object { $_.FullName -match '\\Retail\\' } | Sort-Object FullName -Descending | Select-Object -First 1
}
if (-not $vclibs) {
	$vsRoot = Join-Path $env:ProgramFiles 'Microsoft Visual Studio'
	if (Test-Path $vsRoot) {
		$vclibs = Get-ChildItem $vsRoot -Recurse -Filter 'Microsoft.VCLibs.x64.14.00.appx' -ErrorAction SilentlyContinue |
			Select-Object -First 1
	}
}
if (-not $vclibs) { throw 'Microsoft.VCLibs.x64.14.00.appx was not found (UWP workload missing?)' }
$vclibsVersion = Get-AppxIdentityVersion $vclibs.FullName
Write-Host "VCLibs $vclibsVersion from $($vclibs.FullName)"

# --- 6. Manifest and assets ---
$assets = Join-Path $layout 'Assets'
New-Item -ItemType Directory -Force -Path $assets | Out-Null
Copy-Item (Join-Path $here 'Assets\*.png') $assets -Force

$manifest = Get-Content (Join-Path $here 'AppxManifest.xml.in') -Raw
$manifest = $manifest.Replace('@PACKAGE_NAME@', $PackageName).Replace('@PUBLISHER@', $Publisher).
	Replace('@VERSION@', $Version).Replace('@VCLIBS_MIN_VERSION@', $vclibsVersion)
[IO.File]::WriteAllText((Join-Path $layout 'AppxManifest.xml'), $manifest, (New-Object Text.UTF8Encoding $false))

# --- 7. Pack ---
$appx = Join-Path $OutDir 'LMMS-Xbox-x64.appx'
$msix = Join-Path $OutDir 'LMMS-Xbox-x64.msix'
foreach ($f in $appx, $msix) {
	& $makeappx pack /d $layout /p $f /o
	if ($LASTEXITCODE -ne 0) { throw "makeappx failed for $f" }
}

# --- 8. Sign ---
$cer = Join-Path $OutDir 'LMMS-Dev-Certificate.cer'
if ($env:UWP_SIGNING_PFX_BASE64) {
	$tempDir = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
	$pfx = Join-Path $tempDir 'uwp-signing.pfx'
	[IO.File]::WriteAllBytes($pfx, [Convert]::FromBase64String($env:UWP_SIGNING_PFX_BASE64))
	$pfxPassword = $env:UWP_SIGNING_PFX_PASSWORD
	$cert = New-Object Security.Cryptography.X509Certificates.X509Certificate2($pfx, $pfxPassword)
	Export-Certificate -Cert $cert -FilePath $cer -Type CERT | Out-Null
} else {
	$cert = New-SelfSignedCertificate -Type Custom -Subject $Publisher -KeyUsage DigitalSignature `
		-FriendlyName 'LMMS Xbox Dev' -CertStoreLocation 'Cert:\CurrentUser\My' `
		-NotAfter (Get-Date).AddYears(3) `
		-TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.3', '2.5.29.19={text}')
	$pfxPassword = [Guid]::NewGuid().ToString('N')
	$pfx = Join-Path ([IO.Path]::GetTempPath()) 'lmms-uwp-dev.pfx'
	Export-PfxCertificate -Cert $cert -FilePath $pfx `
		-Password (ConvertTo-SecureString -String $pfxPassword -AsPlainText -Force) | Out-Null
	Export-Certificate -Cert $cert -FilePath $cer -Type CERT | Out-Null
}
if ($cert.Subject -ne $Publisher) {
	Write-Warning "Certificate subject '$($cert.Subject)' differs from the package Publisher '$Publisher'; signing will fail"
}
foreach ($f in $appx, $msix) {
	& $signtool sign /fd SHA256 /f $pfx /p $pfxPassword $f
	if ($LASTEXITCODE -ne 0) { throw "signtool failed for $f" }
}
Remove-Item $pfx -Force -ErrorAction SilentlyContinue

# --- 9. Dependencies and instructions for the Device Portal ---
Copy-Item $vclibs.FullName (Join-Path $OutDir 'Microsoft.VCLibs.x64.14.00.appx') -Force
@"
Installing LMMS on an Xbox (Retail Dev Mode)
============================================
1. Put the console in Dev Mode and open the Device Portal (https://<xbox-ip>:11443).
2. Go to "My games & apps" -> "Add".
3. Choose LMMS-Xbox-x64.appx (or .msix). Under "Dependencies" add Microsoft.VCLibs.x64.14.00.appx
   unless the console already has it. If the portal asks for a certificate, add LMMS-Dev-Certificate.cer.
4. Start the installation and launch LMMS from the "Dev Home" / "My games & apps" list.

Package: $PackageName $Version (x64)   Publisher: $Publisher
"@ | Set-Content (Join-Path $OutDir 'INSTALL-ON-XBOX.txt') -Encoding UTF8

Remove-Item $layout -Recurse -Force
Get-ChildItem $OutDir | Format-Table Name, Length
