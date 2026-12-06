# Builds Libretto for Windows into Windows\build\Libretto-<architecture>:
#
#   the engine from Engine\, as LibrettoCore.dll, with the Swift runtime beside it
#   a string table for each language, from the web, engine and Mac app's catalogues
#   the WinUI app, self-contained, so the folder runs on a PC with nothing installed
#
# Needs the swift.org toolchain, Visual Studio's C++ build tools for both
# architectures and the .NET SDK (see README.md). Either architecture builds
# on either kind of PC.
param(
    [ValidateSet("arm64", "x64")][string[]]$Architecture = @("arm64", "x64"),
    [ValidateSet("Debug", "Release")][string]$Configuration = "Release",
    # After changing only the app's own files.
    [switch]$SkipEngine,
    [switch]$SkipStrings
)
$ErrorActionPreference = "Stop"

$windows = $PSScriptRoot
$root = Split-Path $windows
$build = Join-Path $windows "build"
$stringsDir = Join-Path $build "strings"
$hostArchitecture = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }

function Invoke-Checked([string]$command, [string[]]$arguments) {
    & $command @arguments
    if ($LASTEXITCODE -ne 0) { throw "$command failed ($LASTEXITCODE)." }
}

if (-not $SkipStrings -and (-not $SkipEngine -or -not (Test-Path $stringsDir))) {
    Write-Host "Converting strings..."
    $catalogues = @(
        (Join-Path $root "Web\strings\Localizable.xcstrings"),
        (Join-Path $root "Engine\LibrettoEngine\Localizable.xcstrings"),
        (Join-Path $root "Apple\LibrettoMac\Support\Localizable.xcstrings"),
        (Join-Path $windows "Libretto\Localizable.xcstrings")
    ) -join ","
    Invoke-Checked "swift" @(
        "run", "--package-path", (Join-Path $root "Web\engine\swift"), "--scratch-path", (Join-Path $build "swift-tools"),
        "strings-tool", $stringsDir, "app=$catalogues"
    )
}

if (-not $SkipEngine) {
    $swiftRoot = if ($env:SWIFT_ROOT) { $env:SWIFT_ROOT } else { Join-Path $env:LOCALAPPDATA "Programs\Swift" }
    $swiftVersion = (Get-ChildItem (Join-Path $swiftRoot "Runtimes") | Sort-Object Name | Select-Object -Last 1).Name
}

foreach ($architecture in $Architecture) {
    $platform = if ($architecture -eq "arm64") { "ARM64" } else { "x64" }
    $triple = if ($architecture -eq "arm64") { "aarch64-unknown-windows-msvc" } else { "x86_64-unknown-windows-msvc" }
    $engine = Join-Path $build "engine\$platform"

    if (-not $SkipEngine) {
        Write-Host "Building the engine for $architecture..."
        $scratch = Join-Path $build "swift-$architecture"
        Invoke-Checked "swift" @(
            "build", "--package-path", (Join-Path $root "Engine"), "--scratch-path", $scratch, "--build-system", "native",
            "-c", "release", "--triple", $triple, "--product", "LibrettoCore"
        )
        if (Test-Path $engine) { Remove-Item -Recurse -Force $engine }
        New-Item -ItemType Directory -Force $engine | Out-Null

        # The Swift runtime: installed for this PC's own architecture, a merge module for the other.
        if ($architecture -eq $hostArchitecture) {
            Copy-Item (Join-Path $swiftRoot "Runtimes\$swiftVersion\usr\bin\*.dll") $engine
        } else {
            $module = if ($architecture -eq "arm64") { "rtl.shared.arm64.msm" } else { "rtl.shared.amd64.msm" }
            & (Join-Path $windows "expand-msm.ps1") -Module (Join-Path $swiftRoot "Redistributables\$swiftVersion\$module") -Destination $engine
            Get-ChildItem $engine -Exclude *.dll | Remove-Item -Force
            $redistributable = Get-ChildItem "${env:ProgramFiles(x86)}\Microsoft Visual Studio\*\*\VC\Redist\MSVC\*\$architecture\Microsoft.VC*.CRT" -ErrorAction SilentlyContinue |
                Sort-Object FullName | Select-Object -Last 1
            if ($redistributable) { Copy-Item (Join-Path $redistributable.FullName "*.dll") $engine }
        }
        Copy-Item (Join-Path $scratch "$triple\release\LibrettoCore.dll") $engine
    }

    Write-Host "Building the app for $architecture..."
    Invoke-Checked "dotnet" @(
        "publish", (Join-Path $windows "Libretto\Libretto.csproj"), "-c", $Configuration, "-r", "win-$architecture",
        "-p:Platform=$platform", "-o", (Join-Path $build "Libretto-$architecture"), "-nologo", "-v", "q"
    )
}
Write-Host "Built Libretto into $build"
