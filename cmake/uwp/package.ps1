# Packages an installed LMMS UWP build into a signed .appx / .msix that can be
# installed on an Xbox in Dev Mode through the Xbox Device Portal.
#
# Run from a Visual Studio developer environment (dumpbin must be on PATH)
# with Windows PowerShell 5.1 (needs New-SelfSignedCertificate).
#
# Signing: set UWP_SIGNING_PFX_BASE64 (+ UWP_SIGNING_PFX_PASSWORD) to reuse a
# certificate whose subject equals -Publisher. Otherwise a throwaway
# self-signed certificate is generated and its public part (.cer) is output.
#
# The script FAILS the build when a binary in the package needs a DLL that is
# not in the package (and not provided by the OS / VCLibs). Shipping such a
# package makes the app close instantly on launch, which on Xbox looks like a
# crash back to the home screen. Diagnostics written to -OutDir:
#   dependency-report.txt  every binary and every DLL it imports, with status
#   PACKAGE-CONTENTS.txt   every file that went into the package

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
	[string]$Publisher = 'CN=LMMS Dev',
	# Only for local experiments: do not verify DLL dependencies
	[switch]$SkipDependencyCheck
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

function Assert-AppxContains([string]$appx, [string[]]$required) {
	Add-Type -AssemblyName System.IO.Compression.FileSystem
	$zip = [IO.Compression.ZipFile]::OpenRead($appx)
	try {
		$names = @{}
		foreach ($e in $zip.Entries) { $names[[Uri]::UnescapeDataString($e.FullName).ToLower()] = $true }
		foreach ($r in $required) {
			if (-not $names.ContainsKey($r.ToLower())) { throw "$([IO.Path]::GetFileName($appx)) does not contain $r" }
		}
	} finally { $zip.Dispose() }
}

function Add-Hit($table, [string]$key, [string]$value) {
	if (-not $table.ContainsKey($key)) { $table[$key] = New-Object System.Collections.Generic.List[string] }
	$table[$key].Add($value)
}

# Finds a file by name under the Qt kit (bin first, then anywhere)
function Find-InQt([string]$name) {
	$direct = Join-Path $QtRoot "bin\$name"
	if (Test-Path $direct) { return $direct }
	$hit = Get-ChildItem $QtRoot -Recurse -Filter $name -ErrorAction SilentlyContinue | Select-Object -First 1
	if ($hit) { return $hit.FullName }
	return $null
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
# NOTE: do not pass --no-angle. Qt's WinRT platform plugin (qwinrt.dll) links
# against ANGLE (libEGL.dll / libGLESv2.dll); without them the plugin cannot load
# and the app exits during startup. --no-opengl-sw is fine: opengl32sw.dll is a
# desktop software rasterizer that cannot be used in a UWP package.
$windeployqt = Join-Path $QtRoot 'bin\windeployqt.exe'
if (Test-Path $windeployqt) {
	& $windeployqt --release --no-translations --no-compiler-runtime --no-opengl-sw `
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

# ANGLE (OpenGL ES on top of Direct3D 11) used by the WinRT platform plugin
foreach ($n in 'libEGL.dll', 'libGLESv2.dll') {
	$dst = Join-Path $layout $n
	if (-not (Test-Path $dst)) {
		$src = Find-InQt $n
		if ($src) { Copy-Item $src $dst; Write-Host "Added $n from $src" }
		else { Write-Warning "$n not found in the Qt kit; the dependency check below decides whether that is fatal" }
	}
}
# Shader compiler used by ANGLE
if (-not (Test-Path (Join-Path $layout 'd3dcompiler_47.dll'))) {
	$d3dc = Find-InQt 'd3dcompiler_47.dll'
	if (-not $d3dc) {
		$redist = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Redist\D3D\x64\d3dcompiler_47.dll'
		if (Test-Path $redist) { $d3dc = $redist }
	}
	if ($d3dc) { Copy-Item $d3dc (Join-Path $layout 'd3dcompiler_47.dll'); Write-Host "Added d3dcompiler_47.dll from $d3dc" }
	else { Write-Warning 'd3dcompiler_47.dll not found; ANGLE may be unable to compile shaders' }
}

# --- 3. vcpkg dependency DLLs ---
if (Test-Path $VcpkgBin) {
	Get-ChildItem $VcpkgBin -Filter '*.dll' | Copy-Item -Destination $layout -Force
} else {
	Write-Warning "vcpkg bin directory $VcpkgBin not found; no dependency DLLs were added"
}

# --- 4. Verify every DLL import is satisfied (fails the build when not) ---
$reportLines = New-Object System.Collections.Generic.List[string]
$unresolved = @{}
$desktopOnly = @{}
if ($SkipDependencyCheck) {
	Write-Warning 'DLL dependency check skipped'
} else {
	$dumpbin = Get-Command dumpbin.exe -ErrorAction SilentlyContinue
	if (-not $dumpbin) { throw 'dumpbin.exe not found on PATH (run from a Visual Studio developer prompt) - cannot verify package dependencies' }

	$have = @{}
	Get-ChildItem $layout -Recurse -Filter '*.dll' | ForEach-Object { $have[$_.Name.ToLower()] = $true }
	$sys32 = Join-Path $env:windir 'System32'
	# Provided on the device by the Microsoft.VCLibs framework package
	$vcRuntimeApp = '^(vcruntime140|vcruntime140_1|msvcp140|msvcp140_1|msvcp140_2|msvcp140_atomic_wait|msvcp140_codecvt_ids|concrt140|vccorlib140)_app\.dll$'
	# Desktop C++ runtime: present on a build machine, NOT available to a UWP app on Xbox
	$vcRuntimeDesktop = '^(vcruntime140|vcruntime140_1|msvcp140|msvcp140_1|msvcp140_2|msvcp140_atomic_wait|msvcp140_codecvt_ids|concrt140|vccorlib140|vcomp140)\.dll$'
	# Desktop-only system DLLs: a UWP binary should not import these by name
	$desktopSystem = @('user32.dll', 'gdi32.dll', 'shell32.dll', 'advapi32.dll', 'comctl32.dll', 'comdlg32.dll',
		'imm32.dll', 'winmm.dll', 'shlwapi.dll', 'version.dll', 'setupapi.dll', 'psapi.dll', 'oleaut32.dll')

	Get-ChildItem $layout -Recurse -Include '*.dll', '*.exe' | ForEach-Object {
		$file = $_
		$rel = $file.FullName.Substring($layout.Length + 1)
		$reportLines.Add("== $rel")
		$deps = @(& $dumpbin.Source /nologo /dependents $file.FullName | ForEach-Object {
			if ($_ -match '^\s+(\S+\.dll)\s*$') { $Matches[1].ToLower() }
		})
		foreach ($dep in ($deps | Sort-Object -Unique)) {
			$status = 'ok (packaged)'
			if ($have[$dep]) { }
			elseif ($dep -match '^(api|ext)-ms-') { $status = 'ok (OS api-set)' }
			elseif ($dep -match $vcRuntimeApp) { $status = 'ok (VCLibs)' }
			elseif ($dep -match $vcRuntimeDesktop) {
				$status = 'MISSING - desktop C++ runtime, not available in UWP/Xbox (needs the _app variant)'
				Add-Hit $unresolved $dep $rel
			}
			elseif (($desktopSystem -contains $dep) -and $file.Name -ne 'd3dcompiler_47.dll') {
				$status = 'WARNING - desktop-only system DLL'
				Add-Hit $desktopOnly $dep $rel
			}
			elseif (Test-Path (Join-Path $sys32 $dep)) { $status = 'ok (OS)' }
			else {
				$status = 'MISSING - not packaged and not provided by the OS'
				Add-Hit $unresolved $dep $rel
			}
			$reportLines.Add("   $dep  $status")
		}
	}
}
$reportLines | Set-Content (Join-Path $OutDir 'dependency-report.txt') -Encoding UTF8
foreach ($k in $desktopOnly.Keys) { Write-Warning "Desktop-only DLL $k imported by $($desktopOnly[$k] -join ', ') (may not load on Xbox)" }
if ($unresolved.Count -gt 0) {
	$msg = ($unresolved.Keys | Sort-Object | ForEach-Object { "  $_  (needed by $($unresolved[$_] -join ', '))" }) -join "`n"
	throw "The package would not start: these DLLs are imported but missing:`n$msg"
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
try { $null = [xml]$manifest } catch { throw "AppxManifest.xml is not well-formed: $_" }
[IO.File]::WriteAllText((Join-Path $layout 'AppxManifest.xml'), $manifest, (New-Object Text.UTF8Encoding $false))

# Record exactly what is being packaged
Get-ChildItem $layout -Recurse -File | Sort-Object FullName | ForEach-Object {
	'{0,12}  {1}' -f $_.Length, $_.FullName.Substring($layout.Length + 1)
} | Set-Content (Join-Path $OutDir 'PACKAGE-CONTENTS.txt') -Encoding UTF8

# --- 7. Pack ---
$appx = Join-Path $OutDir 'LMMS-Xbox-x64.appx'
$msix = Join-Path $OutDir 'LMMS-Xbox-x64.msix'
foreach ($f in $appx, $msix) {
	& $makeappx pack /d $layout /p $f /o
	if ($LASTEXITCODE -ne 0) { throw "makeappx failed for $f" }
	Assert-AppxContains $f @('lmms.exe', 'AppxManifest.xml', 'platforms/qwinrt.dll', 'Qt5Core.dll', 'Qt5Gui.dll', 'Qt5Widgets.dll')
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

If LMMS closes right after starting: the app writes lmms-uwp.log to its local data folder
(LocalState). Open it through the Device Portal file explorer (or, on a Windows PC, under
%LOCALAPPDATA%\Packages\<package family name>\LocalState). It contains Qt's plugin-loading
errors. dependency-report.txt and PACKAGE-CONTENTS.txt next to this file list what was packaged.

Package: $PackageName $Version (x64)   Publisher: $Publisher
"@ | Set-Content (Join-Path $OutDir 'INSTALL-ON-XBOX.txt') -Encoding UTF8

Remove-Item $layout -Recurse -Force
Get-ChildItem $OutDir | Format-Table Name, Length
