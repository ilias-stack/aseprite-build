<#
.SYNOPSIS
    Builds Aseprite from source on Windows 10/11 x64 using MSVC (VS 2022), CMake, Ninja and prebuilt Skia.

.DESCRIPTION
    1. Installs prerequisites with winget: VS 2022 Build Tools (C++ workload + Windows SDK 10.0.26100.0),
       Git for Windows, CMake, Ninja.
    2. Clones (or updates) https://github.com/aseprite/aseprite.git into C:\aseprite, with submodules.
    3. Downloads the prebuilt Skia (aseprite-m124, Windows x64 Release) into C:\deps\skia.
    4. Loads the VS 2022 x64 developer environment, runs CMake + Ninja in C:\aseprite\build.
    5. Prints the location of aseprite.exe.

    Must be run from an elevated (Administrator) PowerShell.

.PARAMETER Ref
    Aseprite branch or tag to build (e.g. v1.3.15). Empty = the repository's default branch.

.PARAMETER Clean
    Delete C:\aseprite\build before configuring (use after a failed/changed configuration).

.PARAMETER ForceSkia
    Re-download Skia even if C:\deps\skia already looks complete.

.PARAMETER SkipPrereqs
    Skip the winget installation step (if you already installed everything).

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\build-aseprite.ps1
#>
[CmdletBinding()]
param(
    [string]$AsepriteDir = 'C:\aseprite',
    [string]$SkiaDir     = 'C:\deps\skia',
    [string]$SkiaVersion = 'm124',
    [string]$Ref         = '',
    [switch]$Clean,
    [switch]$ForceSkia,
    [switch]$SkipPrereqs
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # makes Invoke-WebRequest dramatically faster on PS 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$BuildDir   = Join-Path $AsepriteDir 'build'
$SkiaLibDir = Join-Path $SkiaDir 'out\Release-x64'
$SkiaLib    = Join-Path $SkiaLibDir 'skia.lib'
$SdkVersion = '10.0.26100.0'
$VsWhere    = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$VsSetup    = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\setup.exe'
$VsRange    = '[17.0,18.0)'   # Visual Studio 2022 only
$VsComponents = @(
    'Microsoft.VisualStudio.Workload.VCTools',            # "Desktop development with C++" (Build Tools)
    'Microsoft.VisualStudio.Component.VC.Tools.x86.x64',  # MSVC x64/x86 compilers
    'Microsoft.VisualStudio.Component.Windows11SDK.26100' # Windows SDK 10.0.26100.0
)

# ----------------------------------------------------------------------------- helpers

$script:StepNo = 0
function Write-Step([string]$Message) {
    $script:StepNo++
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor DarkCyan
    Write-Host ("[STEP $script:StepNo] $Message") -ForegroundColor Cyan
    Write-Host ('=' * 78) -ForegroundColor DarkCyan
}
function Write-Info([string]$Message) { Write-Host "  -> $Message" -ForegroundColor Gray }
function Write-Ok([string]$Message)   { Write-Host "  [OK] $Message" -ForegroundColor Green }
function Write-Warn([string]$Message) { Write-Host "  [WARN] $Message" -ForegroundColor Yellow }
function Fail([string]$Message) {
    Write-Host ''
    Write-Host "  [ERROR] $Message" -ForegroundColor Red
    Write-Host "  Full log: $script:LogFile" -ForegroundColor Red
    try { Stop-Transcript | Out-Null } catch {}
    exit 1
}

# Run a native command and fail with a clear message if its exit code is non-zero.
function Invoke-Native([string]$What, [scriptblock]$Command) {
    & $Command
    if ($LASTEXITCODE -ne 0) { Fail "$What failed (exit code $LASTEXITCODE)." }
}

function Update-SessionPath {
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $user    = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = "$machine;$user"
}

function Find-Vs2022 {
    if (-not (Test-Path $VsWhere)) { return $null }
    $path = & $VsWhere -latest -products * -version $VsRange `
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if ($path) { return ($path | Select-Object -First 1).Trim() }
    return $null
}

function Find-AnyVs2022 {
    if (-not (Test-Path $VsWhere)) { return $null }
    $path = & $VsWhere -latest -products * -version $VsRange -property installationPath
    if ($path) { return ($path | Select-Object -First 1).Trim() }
    return $null
}

function Test-WindowsSdk {
    $inc = Join-Path ${env:ProgramFiles(x86)} "Windows Kits\10\Include\$SdkVersion\um\windows.h"
    return (Test-Path $inc)
}

# winget exit codes that mean "nothing to do" rather than failure.
$WingetOkCodes = @(
    0,
    -1978335189,  # 0x8A15002B  no applicable update / already up to date
    -1978335135,  # 0x8A150061  package already installed
    3010          # success, reboot required
)

function Install-WingetPackage([string]$Id, [string]$Name, [string[]]$ExtraArgs = @()) {
    Write-Info "Checking $Name ($Id)..."
    & winget list --id $Id --exact --accept-source-agreements | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-Ok "$Name is already installed."
        return
    }
    Write-Info "Installing $Name with winget (this can take a while)..."
    $wingetArgs = @('install', '--id', $Id, '--exact', '--source', 'winget',
                    '--accept-package-agreements', '--accept-source-agreements',
                    '--disable-interactivity') + $ExtraArgs
    & winget @wingetArgs
    $code = $LASTEXITCODE
    if ($WingetOkCodes -notcontains $code) { Fail "winget could not install $Name (exit code $code)." }
    if ($code -eq 3010) { Write-Warn "$Name was installed but asks for a reboot. Reboot after this script if the build fails." }
    Write-Ok "$Name installed."
}

# Drop MinGW / MSYS / Cygwin compilers from PATH for this session only, so CMake can't pick gcc.
function Remove-MinGWFromPath {
    $gitRoot = $null
    $gitCmd  = Get-Command git -ErrorAction SilentlyContinue
    if ($gitCmd) { $gitRoot = Split-Path (Split-Path $gitCmd.Source -Parent) -Parent }

    $kept = @(); $removed = @()
    foreach ($entry in ($env:Path -split ';' | Where-Object { $_ -and $_.Trim() })) {
        $e = $entry.Trim()
        $isGitDir    = $gitRoot -and $e.StartsWith($gitRoot, [StringComparison]::OrdinalIgnoreCase)
        $looksMinGW  = $e -match '(?i)(mingw|msys|cygwin|tdm-gcc|winlibs|w64devkit)'
        $hasGcc      = (Test-Path (Join-Path $e 'gcc.exe')) -or (Test-Path (Join-Path $e 'g++.exe')) -or
                       (Test-Path (Join-Path $e 'c++.exe')) -or (Test-Path (Join-Path $e 'cc.exe'))
        if ($hasGcc -or ($looksMinGW -and -not $isGitDir)) { $removed += $e } else { $kept += $e }
    }
    $env:Path = $kept -join ';'
    if ($removed.Count) {
        Write-Warn 'Removed these MinGW/GCC-like entries from PATH (this session only):'
        $removed | ForEach-Object { Write-Host "         $_" -ForegroundColor Yellow }
    } else {
        Write-Ok 'No MinGW/GCC entries found on PATH.'
    }
}

# Runs VsDevCmd.bat in cmd.exe and imports the resulting environment into this PowerShell session.
function Import-VsDevEnvironment([string]$VsPath) {
    $devCmd = Join-Path $VsPath 'Common7\Tools\VsDevCmd.bat'
    if (-not (Test-Path $devCmd)) { Fail "VsDevCmd.bat not found at $devCmd" }
    Write-Info "Running: `"$devCmd`" -arch=x64 -host_arch=x64"
    # Go through a temporary .cmd file: PowerShell 5.1 mangles nested quotes passed to cmd.exe /c,
    # which breaks paths with spaces such as "C:\Program Files\...".
    $wrapper = Join-Path $env:TEMP ("vsdevenv-" + [guid]::NewGuid().ToString('N') + '.cmd')
    Set-Content -Path $wrapper -Encoding ascii -Value @(
        '@echo off',
        "call `"$devCmd`" -arch=x64 -host_arch=x64 -no_logo",
        'if errorlevel 1 exit /b 1',
        'set'
    )
    try {
        $output = & cmd.exe /d /c $wrapper
        $code = $LASTEXITCODE
    } finally {
        Remove-Item $wrapper -Force -ErrorAction SilentlyContinue
    }
    if ($code -ne 0) { Fail 'VsDevCmd.bat failed to initialise the x64 developer environment.' }
    foreach ($line in $output) {
        if ($line -match '^([^=]+)=(.*)$') {
            [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2], 'Process')
        }
    }
    if ($env:VSCMD_ARG_TGT_ARCH -ne 'x64') { Fail "Developer environment target arch is '$env:VSCMD_ARG_TGT_ARCH', expected x64." }
}

# Reads the compiler CMake actually detected (CMakeFiles\<version>\CMakeCXXCompiler.cmake).
# CMakeCache.txt is not enough: with -DCMAKE_CXX_COMPILER=cl it only stores the bare name "cl".
function Get-CMakeCxxCompiler([string]$Dir) {
    $file = Get-ChildItem -Path (Join-Path $Dir 'CMakeFiles\*\CMakeCXXCompiler.cmake') -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $file) { return $null }
    $text = Get-Content $file.FullName -Raw
    $id   = if ($text -match 'set\(CMAKE_CXX_COMPILER_ID "([^"]*)"\)') { $Matches[1] } else { '' }
    $path = if ($text -match 'set\(CMAKE_CXX_COMPILER "([^"]*)"\)')    { $Matches[1] } else { '' }
    return [pscustomobject]@{ Id = $id; Path = $path }
}

# Given `dumpbin /dependents` output, returns the DLLs a clean Windows PC would not have.
function Get-NonSystemDlls([string[]]$DumpbinLines, [string]$BinDir) {
    $vcRuntime = '^(vcruntime|msvcp|concrt|vccorlib|vcomp)\d'
    foreach ($line in $DumpbinLines) {
        if ($line -notmatch '^\s+([\w.\-]+\.dll)\s*$') { continue }
        $dll = $Matches[1]
        if ($dll -match '^(api|ext)-ms-')                    { continue }  # Windows API sets
        if (Test-Path (Join-Path $BinDir $dll))              { continue }  # shipped next to the exe
        if ($dll -match $vcRuntime)                          { $dll; continue }  # not on every PC
        if (Test-Path (Join-Path "$env:SystemRoot\System32" $dll)) { continue }
        $dll
    }
}

function Resolve-Tool([string]$Name, [string[]]$Preferred) {
    foreach ($p in $Preferred) { if ($p -and (Test-Path $p)) { return (Resolve-Path $p).Path } }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

# ----------------------------------------------------------------------------- preflight

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host 'This script must be run from an elevated PowerShell (Run as Administrator).' -ForegroundColor Red
    exit 1
}
if (-not [Environment]::Is64BitOperatingSystem) {
    Write-Host 'A 64-bit Windows is required.' -ForegroundColor Red
    exit 1
}

New-Item -ItemType Directory -Force -Path (Split-Path $SkiaDir -Parent) | Out-Null
$script:LogFile = Join-Path (Split-Path $SkiaDir -Parent) ("aseprite-build-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))
Start-Transcript -Path $script:LogFile | Out-Null

Write-Host ''
Write-Host 'Aseprite build script (MSVC + Ninja + Skia)' -ForegroundColor White
Write-Host "  Source dir : $AsepriteDir"
Write-Host "  Skia dir   : $SkiaDir"
Write-Host "  Log file   : $script:LogFile"

$sysDrive = Get-PSDrive -Name ($AsepriteDir.Substring(0, 1))
$freeGB = [math]::Round($sysDrive.Free / 1GB, 1)
if ($freeGB -lt 15) { Write-Warn "Only $freeGB GB free on $($sysDrive.Name):. VS Build Tools + Aseprite need roughly 15-20 GB." }

# ----------------------------------------------------------------------------- 1. prerequisites

Write-Step 'Installing prerequisites (VS 2022 Build Tools, Git, CMake, Ninja)'

if ($SkipPrereqs) {
    Write-Warn 'Skipped (-SkipPrereqs).'
} else {
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Fail ('winget was not found. Install/update "App Installer" from the Microsoft Store ' +
              '(https://apps.microsoft.com/detail/9NBLGGH4NNS1), then run this script again.')
    }
    Write-Ok "winget found: $(& winget --version)"

    # --- Visual Studio 2022 (Build Tools, unless a VS 2022 edition is already present)
    $vsAny = Find-AnyVs2022
    if (-not $vsAny) {
        Write-Info 'No Visual Studio 2022 found. Installing VS 2022 Build Tools (several GB, 10-40 minutes)...'
        $override = '--wait --passive --norestart ' + (($VsComponents | ForEach-Object { "--add $_" }) -join ' ') + ' --includeRecommended'
        Install-WingetPackage -Id 'Microsoft.VisualStudio.2022.BuildTools' -Name 'Visual Studio 2022 Build Tools' `
            -ExtraArgs @('--override', $override)
    } else {
        Write-Ok "Visual Studio 2022 found at: $vsAny"
        $needModify = (-not (Find-Vs2022)) -or (-not (Test-WindowsSdk))
        if ($needModify) {
            Write-Info 'Adding missing C++ tools / Windows SDK 10.0.26100.0 to the existing VS 2022 install...'
            if (-not (Test-Path $VsSetup)) { Fail "Visual Studio Installer not found at $VsSetup" }
            $modArgs = @('modify', '--installPath', "`"$vsAny`"", '--passive', '--norestart') +
                       ($VsComponents | ForEach-Object { '--add', $_ }) + @('--includeRecommended')
            # Community/Professional use a different C++ workload id; add it too (ignored if not applicable).
            $modArgs += @('--add', 'Microsoft.VisualStudio.Workload.NativeDesktop')
            $p = Start-Process -FilePath $VsSetup -ArgumentList $modArgs -Wait -PassThru
            if ($p.ExitCode -notin 0, 3010) { Fail "Visual Studio Installer 'modify' failed (exit code $($p.ExitCode))." }
            Write-Ok 'Visual Studio components updated.'
        } else {
            Write-Ok 'MSVC x64 tools and Windows SDK 10.0.26100.0 are already present.'
        }
    }

    Install-WingetPackage -Id 'Git.Git'           -Name 'Git for Windows'
    Install-WingetPackage -Id 'Kitware.CMake'     -Name 'CMake'
    Install-WingetPackage -Id 'Ninja-build.Ninja' -Name 'Ninja'

    Update-SessionPath
}

# Verify everything is actually there.
$VsPath = Find-Vs2022
if (-not $VsPath) { Fail 'Visual Studio 2022 with the MSVC x64 C++ tools was not found (vswhere). Check the VS Installer.' }
Write-Ok "MSVC toolset: $VsPath"
if (-not (Test-WindowsSdk)) { Fail "Windows SDK $SdkVersion is not installed. Add it in the Visual Studio Installer (Individual components)." }
Write-Ok "Windows SDK $SdkVersion present."

$GitExe = Resolve-Tool 'git' @("$env:ProgramFiles\Git\cmd\git.exe")
if (-not $GitExe) { Fail 'git.exe not found. Close this window, open a new elevated PowerShell and re-run (PATH may need refreshing).' }
Write-Ok "Git: $GitExe"

# ----------------------------------------------------------------------------- 2. clone

Write-Step "Getting Aseprite source into $AsepriteDir"

if (Test-Path (Join-Path $AsepriteDir '.git')) {
    Write-Info 'Repository already exists - updating it (git pull + submodules).'
    Push-Location $AsepriteDir
    try {
        if ($Ref) {
            Invoke-Native 'git fetch'    { & $GitExe fetch --tags origin }
            Invoke-Native "git checkout $Ref" { & $GitExe checkout $Ref }
        }
        & $GitExe symbolic-ref -q HEAD | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Invoke-Native 'git pull' { & $GitExe pull --ff-only }
        } else {
            Write-Info 'On a tag (detached HEAD) - nothing to pull.'
        }
        Invoke-Native 'git submodule update' { & $GitExe submodule update --init --recursive }
    } finally { Pop-Location }
} elseif ((Test-Path $AsepriteDir) -and (Get-ChildItem $AsepriteDir -Force | Select-Object -First 1)) {
    Fail "$AsepriteDir exists, is not empty and is not a git repository. Move or delete it, then re-run."
} else {
    $cloneArgs = @('-c', 'core.longpaths=true', 'clone', '--recursive')
    if ($Ref) { $cloneArgs += @('--branch', $Ref) }
    $cloneArgs += @('https://github.com/aseprite/aseprite.git', $AsepriteDir)
    Invoke-Native 'git clone' { & $GitExe @cloneArgs }
}
if (-not (Test-Path (Join-Path $AsepriteDir 'laf\CMakeLists.txt'))) {
    Fail 'Submodules look incomplete (laf\CMakeLists.txt missing). Run: git submodule update --init --recursive'
}
Write-Ok 'Source and submodules are ready.'

# Make sure the Skia branch we download matches what this Aseprite revision asks for.
$installMd = Join-Path $AsepriteDir 'INSTALL.md'
if (Test-Path $installMd) {
    $m = Select-String -Path $installMd -Pattern 'aseprite-(m\d+)' | Select-Object -First 1
    if ($m -and $m.Matches[0].Groups[1].Value -ne $SkiaVersion) {
        $wanted = $m.Matches[0].Groups[1].Value
        Write-Warn "This Aseprite revision's INSTALL.md asks for Skia '$wanted', not '$SkiaVersion'. Using '$wanted'."
        $SkiaVersion = $wanted
    } else {
        Write-Ok "INSTALL.md confirms Skia branch aseprite-$SkiaVersion."
    }
}

# ----------------------------------------------------------------------------- 3. Skia

Write-Step "Getting prebuilt Skia ($SkiaVersion, Windows x64 Release) into $SkiaDir"

$assetName = 'Skia-Windows-Release-x64.zip'
$tagFile   = Join-Path $SkiaDir '.skia-release-tag'

Write-Info 'Looking up the release on GitHub...'
try {
    $releases = Invoke-RestMethod -Uri 'https://api.github.com/repos/aseprite/skia/releases?per_page=50' `
                                  -Headers @{ 'User-Agent' = 'aseprite-build-script' }
} catch {
    Fail "Could not query GitHub releases: $($_.Exception.Message)"
}
$release = $releases | Where-Object { $_.tag_name -like "$SkiaVersion-*" } | Select-Object -First 1
if (-not $release) { Fail "No Skia release with tag '$SkiaVersion-*' found at https://github.com/aseprite/skia/releases" }
$asset = $release.assets | Where-Object { $_.name -eq $assetName } | Select-Object -First 1
if (-not $asset) { Fail "Release $($release.tag_name) has no asset named $assetName" }
Write-Ok "Release: $($release.tag_name)  ($([math]::Round($asset.size / 1MB)) MB)"

$haveTag = if (Test-Path $tagFile) { (Get-Content $tagFile -Raw).Trim() } else { '' }
if ((Test-Path $SkiaLib) -and $haveTag -eq $release.tag_name -and -not $ForceSkia) {
    Write-Ok "Skia $haveTag is already extracted - skipping download."
} else {
    $tmpRoot = Join-Path $env:TEMP ("skia-dl-" + [guid]::NewGuid().ToString('N'))
    $zipPath = Join-Path $tmpRoot $assetName
    $extract = Join-Path $tmpRoot 'x'
    New-Item -ItemType Directory -Force -Path $extract | Out-Null
    try {
        Write-Info "Downloading $($asset.browser_download_url)"
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zipPath -UseBasicParsing
        if ((Get-Item $zipPath).Length -ne $asset.size) { Fail 'Skia download is incomplete (size mismatch). Re-run the script.' }
        Write-Ok 'Downloaded.'

        Write-Info 'Extracting...'
        $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
        if (Test-Path $tar) {
            Invoke-Native 'tar extraction' { & $tar -xf $zipPath -C $extract }
        } else {
            Expand-Archive -Path $zipPath -DestinationPath $extract -Force
        }

        # The zip may contain the files directly or inside one top-level folder.
        $root = $extract
        $top = @(Get-ChildItem $extract -Force)
        if ($top.Count -eq 1 -and $top[0].PSIsContainer -and -not (Test-Path (Join-Path $extract 'out'))) { $root = $top[0].FullName }
        if (-not (Test-Path (Join-Path $root 'out\Release-x64\skia.lib'))) {
            Fail "Unexpected archive layout: out\Release-x64\skia.lib not found inside $assetName."
        }

        if (Test-Path $SkiaDir) {
            Write-Info "Removing old $SkiaDir"
            Remove-Item $SkiaDir -Recurse -Force
        }
        New-Item -ItemType Directory -Force -Path $SkiaDir | Out-Null
        Get-ChildItem $root -Force | Move-Item -Destination $SkiaDir
        Set-Content -Path $tagFile -Value $release.tag_name -Encoding ascii
    } finally {
        Remove-Item $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
if (-not (Test-Path $SkiaLib))                           { Fail "Missing $SkiaLib" }
if (-not (Test-Path (Join-Path $SkiaDir 'include\core'))) { Fail "Missing $SkiaDir\include\core - Skia extraction looks wrong." }
Write-Ok "Skia ready: $SkiaLib"

# ----------------------------------------------------------------------------- 4. build

Write-Step 'Loading the Visual Studio 2022 x64 developer environment'

Import-VsDevEnvironment $VsPath
Remove-MinGWFromPath
$env:CC  = 'cl'
$env:CXX = 'cl'

$ClExe = (Get-Command cl.exe -ErrorAction SilentlyContinue).Source
if (-not $ClExe -or $ClExe -notmatch '(?i)\\Hostx64\\x64\\cl\.exe$') { Fail "x64 MSVC cl.exe not found on PATH after VsDevCmd (got: '$ClExe')." }
Write-Ok "Compiler: $ClExe"

# Prefer the standalone CMake/Ninja installed by winget over the (older) copies bundled with VS.
$CMakeExe = Resolve-Tool 'cmake' @("$env:ProgramFiles\CMake\bin\cmake.exe")
$NinjaExe = Resolve-Tool 'ninja' @("$env:LOCALAPPDATA\Microsoft\WinGet\Links\ninja.exe")
if (-not $CMakeExe) { Fail 'cmake.exe not found.' }
if (-not $NinjaExe) { Fail 'ninja.exe not found.' }
Write-Ok "CMake: $CMakeExe ($((& $CMakeExe --version | Select-Object -First 1)))"
Write-Ok "Ninja: $NinjaExe ($(& $NinjaExe --version))"

Write-Step "Configuring with CMake (in $BuildDir)"

if ($Clean -and (Test-Path $BuildDir)) {
    Write-Info "Deleting $BuildDir (-Clean)"
    Remove-Item $BuildDir -Recurse -Force
}
$cache = Join-Path $BuildDir 'CMakeCache.txt'
if (Test-Path $cache) {
    $c = Get-Content $cache -Raw
    $old = Get-CMakeCxxCompiler $BuildDir
    if ($c -notmatch 'CMAKE_GENERATOR:INTERNAL=Ninja' -or ($old -and $old.Id -ne 'MSVC')) {
        Fail "Existing $cache was made with a different generator/compiler. Re-run with -Clean."
    }
    Write-Info 'Reusing existing build directory (incremental build).'
}
New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null

Push-Location $BuildDir
try {
    $cmakeArgs = @(
        '-DCMAKE_BUILD_TYPE=RelWithDebInfo',
        '-DLAF_BACKEND=skia',
        "-DSKIA_DIR=$SkiaDir",
        "-DSKIA_LIBRARY_DIR=$SkiaLibDir",
        "-DSKIA_LIBRARY=$SkiaLib",
        '-DCMAKE_C_COMPILER=cl',            # force MSVC, never MinGW
        '-DCMAKE_CXX_COMPILER=cl',
        "-DCMAKE_MAKE_PROGRAM=$NinjaExe",
        '-DCMAKE_POLICY_VERSION_MINIMUM=3.5', # lets CMake 4.x accept older third-party CMakeLists
        # libarchive would otherwise link any OpenSSL/mbedTLS/Nettle it finds on the machine
        # (GitHub runners have OpenSSL), making aseprite.exe need libcrypto-3-x64.dll.
        '-DENABLE_OPENSSL=OFF',
        '-DENABLE_MBEDTLS=OFF',
        '-DENABLE_NETTLE=OFF',
        '-G', 'Ninja',
        '..'
    )
    Write-Info ("cmake " + ($cmakeArgs -join ' '))
    Invoke-Native 'CMake configuration' { & $CMakeExe @cmakeArgs }

    $cxx = Get-CMakeCxxCompiler $BuildDir
    if (-not $cxx)            { Fail "Could not find CMakeCXXCompiler.cmake under $BuildDir\CMakeFiles." }
    if ($cxx.Id -ne 'MSVC')   { Fail "CMake selected '$($cxx.Id)' ($($cxx.Path)) instead of MSVC. Re-run with -Clean." }
    Write-Ok "Configured with MSVC + Ninja. C++ compiler: $($cxx.Path)"

    Write-Step 'Compiling Aseprite with Ninja (typically 10-30 minutes)'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-Native 'ninja aseprite' { & $NinjaExe aseprite }
    $sw.Stop()
    Write-Ok ("Build finished in {0:hh\:mm\:ss}." -f $sw.Elapsed)
} finally { Pop-Location }

# ----------------------------------------------------------------------------- 5. result

$exe = Join-Path $BuildDir 'bin\aseprite.exe'
if (-not (Test-Path $exe)) { Fail "Build reported success but $exe does not exist." }

Write-Step 'Checking that aseprite.exe only needs DLLs every Windows PC has'

$dumpbin = (Get-Command dumpbin.exe -ErrorAction SilentlyContinue).Source
if (-not $dumpbin) { Fail 'dumpbin.exe not found in the developer environment.' }
$depLines = & $dumpbin /nologo /dependents $exe
if ($LASTEXITCODE -ne 0) { Fail "dumpbin could not read $exe (exit code $LASTEXITCODE)." }
$depLines | Where-Object { $_ -match '^\s+[\w.\-]+\.dll\s*$' } | ForEach-Object { Write-Info $_.Trim() }
$bad = @(Get-NonSystemDlls -DumpbinLines $depLines -BinDir (Split-Path $exe -Parent))
if ($bad.Count) {
    Fail ("aseprite.exe depends on DLLs that are not part of Windows and would be missing on other PCs: " +
          ($bad -join ', ') + '. Re-run with -Clean; if it persists, a library was picked up from this machine.')
}
Write-Ok 'All DLL dependencies are standard Windows system DLLs.'

Write-Step 'Done'
$sizeMB = [math]::Round((Get-Item $exe).Length / 1MB, 1)
Write-Host ''
Write-Host "  Aseprite was built successfully!" -ForegroundColor Green
Write-Host "  Executable : $exe  ($sizeMB MB)" -ForegroundColor Green
Write-Host "  Run it with: & '$exe'" -ForegroundColor Green
Write-Host '  Keep the whole bin folder together (data\ folder and DLLs live next to the .exe).' -ForegroundColor Gray
Write-Host "  Log file   : $script:LogFile" -ForegroundColor Gray
Write-Host ''

try { Stop-Transcript | Out-Null } catch {}
