# Packs the command-line runner as a standalone Windows archive.
#
#   pwsh tool\package_cli.ps1 [-CliDir build\cli\<arch>] [-OutDir dist] [-Arch x64|arm64] [-Version 1.2.3]
#
# Writes
#   <OutDir>\apiworkbench-cli-<Version>-windows-<Arch>.zip
#   <OutDir>\apiworkbench-cli-<Version>-windows-<Arch>.zip.sha256
#
# The zip holds one folder, apiworkbench-cli-<Version>-windows-<Arch>\, with
# bin\apiworkbench-cli.exe, lib\ (the native library it loads from ..\lib),
# assets\js\ (the script sandbox and libraries it reads from ..\assets\js;
# without them no pre-request or test script can run), LICENSE and README.txt.
# It runs from any folder; nothing is installed.
param(
    [string]$CliDir,
    [string]$OutDir,
    [ValidateSet('x64', 'arm64')]
    [string]$Arch,
    [string]$Version
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$proj = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
if (-not $Arch) {
    switch ($env:PROCESSOR_ARCHITECTURE) {
        'AMD64' { $Arch = 'x64' }
        'ARM64' { $Arch = 'arm64' }
        default { throw "unsupported PROCESSOR_ARCHITECTURE '$env:PROCESSOR_ARCHITECTURE' (AMD64 or ARM64)" }
    }
}
if (-not $CliDir) { $CliDir = Join-Path $proj "build\cli\$Arch" }
if (-not $OutDir) { $OutDir = Join-Path $proj 'dist' }
if (-not $Version) {
    $Version = ((Select-String -Path (Join-Path $proj 'pubspec.yaml') -Pattern '^version:\s*(\S+)').Matches[0].Groups[1].Value -split '\+')[0]
}
$name = "apiworkbench-cli-$Version-windows-$Arch"
$exe = Join-Path $CliDir 'bin\apiworkbench-cli.exe'
if (-not (Test-Path $exe)) { throw "$exe is missing - run tool\build_cli.ps1" }
$scripts = Join-Path $proj 'assets\js'
if (-not (Test-Path (Join-Path $scripts 'sandbox.js'))) { throw "$scripts\sandbox.js is missing" }

$stage = Join-Path ([IO.Path]::GetTempPath()) ([IO.Path]::GetRandomFileName())
$root = Join-Path $stage $name
New-Item -ItemType Directory -Force -Path (Join-Path $root 'bin') | Out-Null
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
try {
    Copy-Item $exe (Join-Path $root 'bin\apiworkbench-cli.exe')
    $libs = Join-Path $CliDir 'lib'
    if ((Test-Path $libs) -and (Get-ChildItem $libs -Recurse -File | Select-Object -First 1)) {
        Copy-Item -Recurse $libs (Join-Path $root 'lib')
    }
    # The script engine reads its sandbox and libraries from files; the zip
    # has no Flutter bundle to find them in, so they go in beside bin\ and lib\.
    $assets = Join-Path $root 'assets\js'
    New-Item -ItemType Directory -Force -Path $assets | Out-Null
    Copy-Item (Join-Path $scripts '*.js') $assets
    Copy-Item (Join-Path $scripts 'LICENSES.md') $assets
    Copy-Item (Join-Path $proj 'LICENSE') (Join-Path $root 'LICENSE')
    (Get-Content -Raw (Join-Path $proj 'tool\cli_archive_README.txt')).
        Replace('@VERSION@', $Version).Replace('@PLATFORM@', "windows $Arch") |
        Set-Content -NoNewline -Encoding utf8 (Join-Path $root 'README.txt')

    $zip = Join-Path (Resolve-Path $OutDir).Path "$name.zip"
    Remove-Item -Force $zip, "$zip.sha256" -ErrorAction SilentlyContinue
    # Entry names with forward slashes, whatever the PowerShell version.
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [IO.Compression.ZipFile]::Open($zip, 'Create')
    try {
        foreach ($f in Get-ChildItem $root -Recurse -File) {
            $rel = $f.FullName.Substring($stage.Length).TrimStart('\', '/').Replace('\', '/')
            [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $f.FullName, $rel, 'Optimal') | Out-Null
        }
    } finally { $archive.Dispose() }

    $hash = (Get-FileHash -Algorithm SHA256 $zip).Hash.ToLower()
    [IO.File]::WriteAllText("$zip.sha256", "$hash  $name.zip`n")
    "Packed $zip"
    "$hash  $name.zip"
} finally {
    Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue
}
