[CmdletBinding()]
param(
    [string]$BuildConfig = "Release"
)

$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$VfsDir = Join-Path $RepoRoot "Modules\CloudStreamVFS"
$BuildDir = Join-Path $RepoRoot "build\vfs-windows"

Write-Host "==> KernelPlay CloudStreamVFS Windows Test Runner" -ForegroundColor Cyan

$cmakeCmd = Get-Command cmake -ErrorAction SilentlyContinue
if (-not $cmakeCmd) {
    $possibleCMake = @(
        "C:\Program Files\CMake\bin\cmake.exe",
        "C:\Program Files\Microsoft Visual Studio\2022\Community\Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe"
    )
    foreach ($p in $possibleCMake) {
        if (Test-Path $p) {
            $cmakeCmd = Get-Command $p
            break
        }
    }
}

$compilerKind = $null
if (Get-Command cl -ErrorAction SilentlyContinue) {
    $compilerKind = "cl"
} elseif (Get-Command clang++ -ErrorAction SilentlyContinue) {
    $compilerKind = "clang++"
} elseif (Get-Command g++ -ErrorAction SilentlyContinue) {
    $compilerKind = "g++"
}

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vsDevBat = $null
if (-not $compilerKind -and (Test-Path $vswhere)) {
    $vsInstall = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>$null
    if ($vsInstall) {
        $candidate = Join-Path $vsInstall "VC\Auxiliary\Build\vcvars64.bat"
        if (Test-Path $candidate) {
            $vsDevBat = $candidate
            $compilerKind = "vcvars64"
        }
    }
}

if (-not $compilerKind) {
    Write-Error @"
No se encontró ningún compilador C++17 (MSVC cl.exe, clang++ o g++).
Instala CMake y el toolchain con winget:
  winget install Kitware.CMake
  winget install Microsoft.VisualStudio.2022.BuildTools
  winget install Microsoft.WindowsSDK.10.0.26100
"@
    exit 1
}

if ($compilerKind -eq "vcvars64") {
    $hasWinSdk = $false
    foreach ($sdkRoot in @("${env:ProgramFiles(x86)}\Windows Kits\10\Include", "${env:ProgramFiles}\Windows Kits\10\Include")) {
        if (Test-Path $sdkRoot) {
            $versions = Get-ChildItem $sdkRoot -Directory -ErrorAction SilentlyContinue
            if ($versions.Count -gt 0) {
                $hasWinSdk = $true
                break
            }
        }
    }
    if (-not $hasWinSdk) {
        Write-Error @"
Se detectó Visual Studio 2022 (cl.exe), pero falta el Windows SDK (headers ucrt/um como stddef.h y windows.h).
Ejecuta en PowerShell:
  winget install Kitware.CMake
  winget install Microsoft.WindowsSDK.10.0.26100
(Alternativa ligera GCC/UCRT todo-en-uno: winget install Kitware.CMake BrechtSanders.WinLibs.POSIX.UCRT)
"@
        exit 1
    }
}

if ($cmakeCmd) {
    Write-Host "==> Usando CMake: $($cmakeCmd.Source)" -ForegroundColor Green
    if ($compilerKind -eq "vcvars64") {
        $cmdLine = "call `"$vsDevBat`" && `"$($cmakeCmd.Source)`" -S `"$VfsDir`" -B `"$BuildDir`" && `"$($cmakeCmd.Source)`" --build `"$BuildDir`" --config $BuildConfig && ctest --test-dir `"$BuildDir`" -C $BuildConfig --output-on-failure"
        cmd.exe /c $cmdLine
        exit $LASTEXITCODE
    } else {
        $cmakeGenArgs = @()
        if ($compilerKind -eq "g++" -and (Get-Command mingw32-make -ErrorAction SilentlyContinue)) {
            $cmakeGenArgs += @("-G", "MinGW Makefiles")
        }
        & $cmakeCmd.Source @cmakeGenArgs -S $VfsDir -B $BuildDir
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        & $cmakeCmd.Source --build $BuildDir --config $BuildConfig
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        ctest --test-dir $BuildDir -C $BuildConfig --output-on-failure
        exit $LASTEXITCODE
    }
}

Write-Warning "CMake no está instalado (instálalo con: winget install Kitware.CMake). Compilando directamente con $compilerKind..."

New-Item -ItemType Directory -Force -Path $BuildDir | Out-Null
$exePath = Join-Path $BuildDir "csvfs_native_tests.exe"
$incVfs = Join-Path $VfsDir "include"
$incSrc = Join-Path $VfsDir "src"
$incAdapter = Join-Path $RepoRoot "Modules\CoreAdapters\Cpp"
$src1 = Join-Path $VfsDir "src\CloudStreamVFS.cpp"
$src2 = Join-Path $VfsDir "src\PlatformFileIO.cpp"
$srcTest = Join-Path $VfsDir "tests\csvfs_native_tests.cpp"

if ($compilerKind -eq "vcvars64" -or $compilerKind -eq "cl") {
    $clFlags = "/nologo /std:c++17 /EHsc /O2 /W4 /utf-8 /I`"$incVfs`" /I`"$incSrc`" /I`"$incAdapter`" `"$src1`" `"$src2`" `"$srcTest`" /Fe:`"$exePath`" /Fo:`"$BuildDir\\`""
    if ($compilerKind -eq "vcvars64") {
        $cmdLine = "call `"$vsDevBat`" >nul && cl.exe $clFlags && `"$exePath`""
        cmd.exe /c $cmdLine
        exit $LASTEXITCODE
    } else {
        cmd.exe /c "cl.exe $clFlags && `"$exePath`""
        exit $LASTEXITCODE
    }
} else {
    & $compilerKind -std=c++17 -O2 -Wall -Wextra -Wpedantic "-I$incVfs" "-I$incSrc" "-I$incAdapter" $src1 $src2 $srcTest -o $exePath
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    & $exePath
    exit $LASTEXITCODE
}
