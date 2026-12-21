param([Parameter(Mandatory)][string]$App)

$ErrorActionPreference = 'Stop'
$executable = (Resolve-Path $App).Path
$folder = [IO.Directory]::CreateTempSubdirectory()
$destination = Join-Path $folder.FullName 'Review copy.pdf'

function Invoke-LibrettoExport([string]$Source) {
    $start = [Diagnostics.ProcessStartInfo]::new($executable)
    $start.ArgumentList.Add($Source)
    $start.ArgumentList.Add('--pdf')
    $start.ArgumentList.Add($destination)
    $process = [Diagnostics.Process]::Start($start)
    if (!$process.WaitForExit(120000)) { throw "Export timed out for $Source" }
    return $process.ExitCode
}

try {
    [IO.File]::WriteAllText($destination, 'original')
    $missing = Join-Path $folder.FullName 'Missing.docx'
    if ((Invoke-LibrettoExport $missing) -ne 1 -or [IO.File]::ReadAllText($destination) -ne 'original') {
        throw 'A missing input must fail without replacing the destination'
    }
    $printer = Get-CimInstance Win32_Printer -Filter "Name='Microsoft Print to PDF'" -ErrorAction SilentlyContinue
    if (!$printer) {
        Write-Host 'Microsoft Print to PDF unavailable. Skipping PDF rendering.'
        return
    }
    foreach ($name in 'Web/engine/tests/TallRow.docx', 'Web/engine/tests/PageLayout.docx', 'Apple/LibrettoTests/Resources/TwoPages.pages',
                      'Apple/LibrettoTests/Resources/Equations.docx', 'Web/engine/tests/EquationBreaks.docx',
                      'Web/engine/tests/MixedGroup.docx', 'Web/engine/tests/Matrix.docx') {
        $source = (Resolve-Path $name).Path
        [IO.File]::WriteAllText($destination, 'original')
        if ((Invoke-LibrettoExport $source) -ne 0) { throw "Export failed for $name" }
        $bytes = [IO.File]::ReadAllBytes($destination)
        if ($bytes.Length -lt 1024 -or [Text.Encoding]::ASCII.GetString($bytes, 0, 5) -ne '%PDF-' -or
            ![Text.Encoding]::ASCII.GetString($bytes, $bytes.Length - 64, 64).Contains('%%EOF')) {
            throw "Invalid PDF for $name"
        }
        if ($name.EndsWith('TallRow.docx')) {
            $pages = [regex]::Matches([Text.Encoding]::ASCII.GetString($bytes), '/Type\s*/Page\b').Count
            if ($pages -lt 3) { throw "Oversized row exported only $pages pages" }
            Write-Host "Oversized row exported $pages pages"
        }
        Write-Host "$name exported $($bytes.Length) bytes"
    }
} finally {
    $folder.Delete($true)
}
