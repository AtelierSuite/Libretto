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

# The DLLs a PE file imports, delay-loaded ones included.
function Get-DllImports([string]$path) {
    $bytes = [IO.File]::ReadAllBytes($path)
    $pe = [BitConverter]::ToInt32($bytes, 0x3C)
    $sectionCount = [BitConverter]::ToUInt16($bytes, $pe + 6)
    $optional = $pe + 24
    $directories = $optional + $(if ([BitConverter]::ToUInt16($bytes, $optional) -eq 0x20B) { 112 } else { 96 })
    $sections = $optional + [BitConverter]::ToUInt16($bytes, $pe + 20)
    $offset = {
        param($rva)
        for ($i = 0; $i -lt $sectionCount; $i++) {
            $s = $sections + 40 * $i
            $start = [BitConverter]::ToUInt32($bytes, $s + 12)
            if ($rva -ge $start -and $rva -lt $start + [Math]::Max([BitConverter]::ToUInt32($bytes, $s + 8), [BitConverter]::ToUInt32($bytes, $s + 16))) {
                return $rva - $start + [BitConverter]::ToUInt32($bytes, $s + 20)
            }
        }
        -1
    }
    $name = {
        param($rva)
        $at = & $offset $rva
        $end = [Array]::IndexOf($bytes, [byte]0, $at)
        [Text.Encoding]::ASCII.GetString($bytes, $at, $end - $at)
    }
    # Import directory (1): 20-byte entries, name at +12. Delay-load directory (13): 32-byte entries, name at +4.
    foreach ($table in @(@{ Index = 1; Size = 20; Name = 12 }, @{ Index = 13; Size = 32; Name = 4 })) {
        $rva = [BitConverter]::ToUInt32($bytes, $directories + 8 * $table.Index)
        if ($rva -eq 0) { continue }
        $at = & $offset $rva
        while ($at -ge 0 -and ($nameRva = [BitConverter]::ToUInt32($bytes, $at + $table.Name)) -ne 0) {
            & $name $nameRva
            $at += $table.Size
        }
    }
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
            if (-not $redistributable) { throw "The Visual C++ runtime for $architecture is missing. Install the C++ build tools for that architecture." }
            Copy-Item (Join-Path $redistributable.FullName "*.dll") $engine
        }
        Copy-Item (Join-Path $scratch "$triple\release\LibrettoCore.dll") $engine

        # Only the runtime DLLs LibrettoCore.dll loads, directly or through another of them.
        $staged = @{}
        Get-ChildItem $engine -Filter *.dll | ForEach-Object { $staged[$_.Name.ToLowerInvariant()] = $_.FullName }
        $needed = @{ "librettocore.dll" = $true }
        $queue = [Collections.Generic.Queue[string]]::new()
        $queue.Enqueue("librettocore.dll")
        while ($queue.Count -gt 0) {
            foreach ($import in Get-DllImports $staged[$queue.Dequeue()]) {
                $name = $import.ToLowerInvariant()
                if ($staged.ContainsKey($name) -and -not $needed.ContainsKey($name)) { $needed[$name] = $true; $queue.Enqueue($name) }
            }
        }
        $staged.Keys | Where-Object { -not $needed.ContainsKey($_) } | ForEach-Object { Remove-Item -Force $staged[$_] }
    }

    Write-Host "Building the app for $architecture..."
    Invoke-Checked "dotnet" @(
        "publish", (Join-Path $windows "Libretto\Libretto.csproj"), "-c", $Configuration, "-r", "win-$architecture",
        "-p:Platform=$platform", "-o", (Join-Path $build "Libretto-$architecture"), "-nologo", "-v", "q"
    )
}
Write-Host "Built Libretto into $build"
