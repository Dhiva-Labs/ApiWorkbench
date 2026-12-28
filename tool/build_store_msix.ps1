# Builds the Microsoft Store package (build\windows\x64\runner\Release\ApiWorkbench.msix).
#
#   powershell -ExecutionPolicy Bypass -File tool\build_store_msix.ps1
#   pwsh tool\build_store_msix.ps1 -Arch arm64 -OutDir dist
#
# -Arch is x64 or arm64 and defaults to the machine's own architecture. The
# x64 package keeps its name (ApiWorkbench.msix) and place; the arm64 package
# is ApiWorkbench-arm64.msix in build\windows\arm64\runner\Release. -OutDir
# writes the package there instead.
#
# Builds the app, packs it with `dart run msix:create --store`.
param(
  [ValidateSet('x64', 'arm64')]
  [string]$Arch,
  [string]$OutDir
)
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)

if (-not $Arch) {
  switch ($env:PROCESSOR_ARCHITECTURE) {
    'AMD64' { $Arch = 'x64' }
    'ARM64' { $Arch = 'arm64' }
    default { throw "unsupported PROCESSOR_ARCHITECTURE '$env:PROCESSOR_ARCHITECTURE' (AMD64 or ARM64)" }
  }
}
$release = "build\windows\$Arch\runner\Release"

flutter build windows --release
if ($LASTEXITCODE -ne 0) { throw "flutter build windows failed ($LASTEXITCODE)" }

# msix:create assumes x64 on every host, so the architecture is explicit.
$msixArgs = @('--store', '--build-windows', 'false', '--architecture', $Arch)
if ($Arch -ne 'x64') { $msixArgs += @('--output-name', "ApiWorkbench-$Arch") }
if ($OutDir) {
  New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
  $msixArgs += @('--output-path', (Resolve-Path $OutDir).Path)
}
dart run msix:create @msixArgs
if ($LASTEXITCODE -ne 0) { throw "msix:create failed ($LASTEXITCODE)" }

Get-ChildItem $(if ($OutDir) { $OutDir } else { $release }) -Filter *.msix |
  Format-Table Name, Length, LastWriteTime
