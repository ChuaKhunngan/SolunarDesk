param(
    [ValidateSet("x64", "ARM64")]
    [string]$Arch = "x64",
    [string]$WdkVersion = "10.0.26100.0",
    [string]$Version = "0.6.10.0",
    [switch]$SelfSign,
    [string]$CertSubject = "CN=SolunarDesk Virtual Display Driver"
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$KitRoot = "${env:ProgramFiles(x86)}\Windows Kits\10"
$OutDir = Join-Path $ScriptDir "dist\$Arch"
$ObjDir = Join-Path $ScriptDir "obj\$Arch"

New-Item -ItemType Directory -Force -Path $OutDir, $ObjDir | Out-Null

# Locate Visual Studio 2022 vcvarsall.bat
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vsPath = & $vswhere -products * -latest -property installationPath
if (-not $vsPath) {
    throw "Visual Studio / BuildTools not found."
}
$vcvars = Join-Path $vsPath "VC\Auxiliary\Build\vcvarsall.bat"
$vcArch = if ($Arch -eq "ARM64") { "amd64_arm64" } else { "amd64" }

# Import MSVC environment into current PowerShell session
$envDump = cmd /c "`"$vcvars`" $vcArch >nul && set"
foreach ($line in $envDump) {
    if ($line -match "^([^=]+)=(.*)$") {
        [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2], "Process")
    }
}

$archDir = if ($Arch -eq "ARM64") { "arm64" } else { "x64" }
$infArch = if ($Arch -eq "ARM64") { "arm64" } else { "amd64" }
$infOs = if ($Arch -eq "ARM64") { "10_VB_ARM64" } else { "10_VB_X64" }

$incArgs = @(
    "/I`"$ScriptDir\Common\Include`""
    "/I`"$KitRoot\Include\wdf\umdf\2.25`""
    "/I`"$KitRoot\Include\$WdkVersion\um\iddcx\1.10`""
    "/I`"$KitRoot\Include\$WdkVersion\um`""
    "/I`"$KitRoot\Include\$WdkVersion\shared`""
    "/I`"$KitRoot\Include\$WdkVersion\ucrt`""
)

$defArgs = @(
    "/DUMDF_DRIVER"
    "/DUMDF_VERSION_MAJOR=2"
    "/DUMDF_VERSION_MINOR=25"
    "/DIDDCX_VERSION_MAJOR=1"
    "/DIDDCX_VERSION_MINOR=10"
    "/DIDDCX_MINIMUM_VERSION_REQUIRED=4"
    "/D_ATL_NO_WIN_SUPPORT"
    "/DUNICODE"
    "/D_UNICODE"
    "/DNDEBUG"
)
if ($Arch -eq "ARM64") {
    $defArgs += @("/D_WIN64", "/D_ARM64_", "/DARM64")
} else {
    $defArgs += @("/D_WIN64", "/D_AMD64_", "/DAMD64")
}

$srcFile = Join-Path $ScriptDir "SolunarVDD\Driver.cpp"
$objFile = Join-Path $ObjDir "Driver.obj"
$dllFile = Join-Path $OutDir "SolunarVDD.dll"

Write-Host "==> Compiling SolunarVDD ($Arch, UMDF 2.25, IddCx 1.10)..."
$clArgs = @(
    "/nologo", "/c", "/O2", "/MT", "/EHsc", "/W3", "/utf-8", "/wd4005", "/std:c++17", "/GS", "/sdl"
) + $incArgs + $defArgs + @("/Fo`"$objFile`"", "`"$srcFile`"")

& cl.exe @clArgs
if ($LASTEXITCODE -ne 0) { throw "cl.exe failed with exit code $LASTEXITCODE" }

Write-Host "==> Linking SolunarVDD.dll..."
$linkArgs = @(
    "/nologo"
    "/DLL"
    "/OUT:`"$dllFile`""
    "/MACHINE:$Arch"
    "/SUBSYSTEM:WINDOWS,10.00"
    "/OPT:REF"
    "/OPT:ICF"
    "/DYNAMICBASE"
    "/NXCOMPAT"
    "/HIGHENTROPYVA"
    "/LIBPATH:`"$KitRoot\Lib\wdf\umdf\$archDir\2.25`""
    "/LIBPATH:`"$KitRoot\Lib\$WdkVersion\um\$archDir\iddcx\1.10`""
    "/LIBPATH:`"$KitRoot\Lib\$WdkVersion\um\$archDir`""
    "/LIBPATH:`"$KitRoot\Lib\$WdkVersion\ucrt\$archDir`""
    "`"$objFile`""
    "WdfDriverStubUm.lib"
    "iddcxstub.lib"
    "ntdll.lib"
    "OneCoreUAP.lib"
    "avrt.lib"
    "dxgi.lib"
    "d3d11.lib"
    "advapi32.lib"
    "ole32.lib"
    "user32.lib"
)
& link.exe @linkArgs
if ($LASTEXITCODE -ne 0) { throw "link.exe failed with exit code $LASTEXITCODE" }
Remove-Item (Join-Path $OutDir "SolunarVDD.lib"), (Join-Path $OutDir "SolunarVDD.exp") -ErrorAction SilentlyContinue

Write-Host "==> Stamping SolunarVDD.inf..."
$infDst = Join-Path $OutDir "SolunarVDD.inf"
Copy-Item (Join-Path $ScriptDir "SolunarVDD\SolunarVDD.inf") $infDst -Force
$stampinf = Join-Path $KitRoot "bin\$WdkVersion\x64\stampinf.exe"
& $stampinf -f $infDst -a $infArch -k 2.25 -u 2.25.0 -v $Version -d *
if ($LASTEXITCODE -ne 0) { throw "stampinf.exe failed with exit code $LASTEXITCODE" }

Write-Host "==> Generating solunarvdd.cat..."
$inf2cat = Join-Path $KitRoot "bin\$WdkVersion\x86\Inf2Cat.exe"
& $inf2cat /driver:"$OutDir" /os:$infOs /uselocaltime
if ($LASTEXITCODE -ne 0) { throw "Inf2Cat.exe failed with exit code $LASTEXITCODE" }

if ($SelfSign) {
    Write-Host "==> Self-signing SolunarVDD.dll and solunarvdd.cat..."
    $cert = Get-ChildItem Cert:\CurrentUser\My | Where-Object { $_.Subject -eq $CertSubject } | Select-Object -First 1
    if (-not $cert) {
        $cert = New-SelfSignedCertificate `
            -Type CodeSigningCert `
            -Subject $CertSubject `
            -CertStoreLocation "Cert:\CurrentUser\My" `
            -KeyAlgorithm RSA `
            -KeyLength 2048 `
            -HashAlgorithm SHA256 `
            -NotAfter (Get-Date).AddYears(10)
    }
    $cerOut = Join-Path $OutDir "SolunarVDD.cer"
    Export-Certificate -Cert $cert -FilePath $cerOut -Force | Out-Null

    $signtool = Join-Path $KitRoot "bin\$WdkVersion\x64\signtool.exe"
    $catFile = Join-Path $OutDir "solunarvdd.cat"
    & $signtool sign /v /sha1 $cert.Thumbprint /fd SHA256 $dllFile
    if ($LASTEXITCODE -ne 0) { throw "signtool failed on DLL" }
    & $signtool sign /v /sha1 $cert.Thumbprint /fd SHA256 $catFile
    if ($LASTEXITCODE -ne 0) { throw "signtool failed on CAT" }
}

Write-Host "==> Build complete! Output in $OutDir"
Get-ChildItem $OutDir | Select-Object Name, Length, LastWriteTime
