param(
    [ValidateSet("x64", "ARM64")]
    [string]$Arch = "x64",
    [string]$WdkVersion = "10.0.26100.0",
    [string]$Version = "0.6.11.0",
    [string]$KitRoot = "${env:ProgramFiles(x86)}\Windows Kits\10",
    [string]$NuGetPackagesDir = "",
    [switch]$SelfSign,
    [string]$CertSubject = "CN=SolunarDesk Virtual Display Driver"
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$OutDir = Join-Path $ScriptDir "dist\$Arch"
$ObjDir = Join-Path $ScriptDir "obj\$Arch"

New-Item -ItemType Directory -Force -Path $OutDir, $ObjDir | Out-Null

$archDir = if ($Arch -eq "ARM64") { "arm64" } else { "x64" }
$infArch = if ($Arch -eq "ARM64") { "arm64" } else { "amd64" }
$infOs = if ($Arch -eq "ARM64") { "10_VB_ARM64" } else { "10_VB_X64" }

# Resolve WDK / SDK roots (supports both standard Windows Kits install and NuGet WDK packages)
$WdkRoot = $KitRoot
$SdkIncRoot = $KitRoot
$SdkLibRoot = $KitRoot

if ($NuGetPackagesDir -and (Test-Path $NuGetPackagesDir)) {
    $nugetAbs = (Resolve-Path $NuGetPackagesDir).Path
    $wdkPkg = Get-ChildItem -Path $nugetAbs -Directory -Filter "Microsoft.Windows.WDK.$Arch.*" |
        Sort-Object Name -Descending | Select-Object -First 1
    if (-not $wdkPkg) {
        throw "Microsoft.Windows.WDK.$Arch package not found under $nugetAbs"
    }
    $WdkRoot = Join-Path $wdkPkg.FullName "c"
    Write-Host "==> Using NuGet WDK root: $WdkRoot"

    # Auto-detect WDK version folder (e.g. 10.0.26100.0) if requested version is absent
    if (-not (Test-Path (Join-Path $WdkRoot "Include\$WdkVersion"))) {
        $detectedVer = Get-ChildItem -Path (Join-Path $WdkRoot "Include") -Directory |
            Where-Object { $_.Name -match '^10\.0\.' } |
            Sort-Object Name -Descending | Select-Object -First 1
        if ($detectedVer) {
            $WdkVersion = $detectedVer.Name
            Write-Host "==> Auto-detected WDK version: $WdkVersion"
        }
    }

    # Arch-neutral SDK CPP package holds Include\10.0.xxxxx.0\{um,shared,ucrt}
    $sdkIncPkg = Get-ChildItem -Path $nugetAbs -Directory -Filter "Microsoft.Windows.SDK.CPP.*" |
        Where-Object { Test-Path (Join-Path $_.FullName "c\Include\$WdkVersion\um") } |
        Sort-Object Name -Descending | Select-Object -First 1
    if ($sdkIncPkg) {
        $SdkIncRoot = Join-Path $sdkIncPkg.FullName "c"
        Write-Host "==> Using NuGet SDK Include root: $SdkIncRoot"
    }

    # Arch-specific SDK CPP package holds Lib\10.0.xxxxx.0\{um,ucrt}\<arch>
    $sdkLibPkg = Get-ChildItem -Path $nugetAbs -Directory -Filter "Microsoft.Windows.SDK.CPP.$Arch.*" |
        Where-Object { Test-Path (Join-Path $_.FullName "c\Lib\$WdkVersion\um\$archDir") } |
        Sort-Object Name -Descending | Select-Object -First 1
    if ($sdkLibPkg) {
        $SdkLibRoot = Join-Path $sdkLibPkg.FullName "c"
        Write-Host "==> Using NuGet SDK Lib root: $SdkLibRoot"
    }
}

function Find-KitTool {
    param(
        [string]$ToolName,
        [string[]]$PreferredArchOrder = @("x64", "x86", "arm64")
    )
    $searchRoots = @($WdkRoot, $SdkIncRoot, $SdkLibRoot, $KitRoot) | Select-Object -Unique
    foreach ($root in $searchRoots) {
        if (-not $root) { continue }
        $binBase = Join-Path $root "bin"
        if (-not (Test-Path $binBase)) { continue }
        foreach ($a in $PreferredArchOrder) {
            $exact = Join-Path $binBase "$WdkVersion\$a\$ToolName"
            if (Test-Path $exact) { return $exact }
        }
        $found = Get-ChildItem -Path $binBase -Filter $ToolName -Recurse -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending | Select-Object -First 1
        if ($found) { return $found.FullName }
    }
    throw "Required WDK/SDK tool '$ToolName' not found under: $($searchRoots -join ', ')"
}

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

$incArgs = @(
    "/I`"$ScriptDir\Common\Include`""
    "/I`"$WdkRoot\Include\wdf\umdf\2.25`""
    "/I`"$WdkRoot\Include\$WdkVersion\um\iddcx\1.10`""
    "/I`"$SdkIncRoot\Include\$WdkVersion\um`""
    "/I`"$SdkIncRoot\Include\$WdkVersion\shared`""
    "/I`"$SdkIncRoot\Include\$WdkVersion\ucrt`""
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
    "/LIBPATH:`"$WdkRoot\Lib\wdf\umdf\$archDir\2.25`""
    "/LIBPATH:`"$WdkRoot\Lib\$WdkVersion\um\$archDir\iddcx\1.10`""
    "/LIBPATH:`"$SdkLibRoot\Lib\$WdkVersion\um\$archDir`""
    "/LIBPATH:`"$SdkLibRoot\Lib\$WdkVersion\ucrt\$archDir`""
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
$stampinf = Find-KitTool -ToolName "stampinf.exe" -PreferredArchOrder @("x64", "x86", "arm64")
& $stampinf -f $infDst -a $infArch -k 2.25 -u 2.25.0 -v $Version -d *
if ($LASTEXITCODE -ne 0) { throw "stampinf.exe failed with exit code $LASTEXITCODE" }

Write-Host "==> Generating solunarvdd.cat..."
$inf2cat = Find-KitTool -ToolName "Inf2Cat.exe" -PreferredArchOrder @("x86", "x64", "arm64")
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

    $signtool = Find-KitTool -ToolName "signtool.exe" -PreferredArchOrder @("x64", "x86", "arm64")
    $catFile = Join-Path $OutDir "solunarvdd.cat"
    & $signtool sign /v /sha1 $cert.Thumbprint /fd SHA256 $dllFile
    if ($LASTEXITCODE -ne 0) { throw "signtool failed on DLL" }
    & $signtool sign /v /sha1 $cert.Thumbprint /fd SHA256 $catFile
    if ($LASTEXITCODE -ne 0) { throw "signtool failed on CAT" }
}

Write-Host "==> Build complete! Output in $OutDir"
Get-ChildItem $OutDir | Select-Object Name, Length, LastWriteTime
