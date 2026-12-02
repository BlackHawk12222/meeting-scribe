# Packs dist\Scribe (the PyInstaller folder) into an UNSIGNED Scribe-Windows.msix for the Microsoft Store
# (the Store signs it). Needs the Windows SDK (MakeAppx.exe, MakePri.exe). Run from the windows\ folder
# after packaging\build.ps1:   powershell -ExecutionPolicy Bypass -File packaging\build_msix.ps1
#
# Identity: set these to the values Partner Center shows under Product management > Product identity.
# Until then the placeholders below are used (fine for testing, not accepted by the Store).
#   MSIX_IDENTITY_NAME           Package/Identity/Name            (placeholder SCRIBE-PLACEHOLDER.Scribe)
#   MSIX_PUBLISHER               Package/Identity/Publisher       (placeholder CN=SCRIBE-PLACEHOLDER)
#   MSIX_PUBLISHER_DISPLAY_NAME  Package/Properties/PublisherDisplayName
#   MSIX_DISPLAY_NAME            the app's name (placeholder Scribe; must match the reserved name)
$ErrorActionPreference = "Stop"

function Or-Default($v, $d) { if ([string]::IsNullOrWhiteSpace($v)) { $d } else { $v.Trim() } }
$idName = Or-Default $env:MSIX_IDENTITY_NAME "SCRIBE-PLACEHOLDER.Scribe"
$publisher = Or-Default $env:MSIX_PUBLISHER "CN=SCRIBE-PLACEHOLDER"
$pubDisplay = Or-Default $env:MSIX_PUBLISHER_DISPLAY_NAME "SCRIBE-PLACEHOLDER"
$display = Or-Default $env:MSIX_DISPLAY_NAME "Scribe"

$ver = (Select-String -Path scribe\__init__.py -Pattern '__version__ = "(\d+)\.(\d+)\.(\d+)').Matches[0].Groups
$version = "{0}.{1}.{2}.0" -f $ver[1].Value, $ver[2].Value, $ver[3].Value  # Store: last part must be 0

$sdk = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\makeappx.exe" -ErrorAction SilentlyContinue |
  Sort-Object { [version]($_.Directory.Parent.Name) } -Descending | Select-Object -First 1
if (-not $sdk) { throw "Windows SDK MakeAppx.exe not found" }
$bin = $sdk.Directory.FullName
Write-Host "Windows SDK tools: $bin"

if (-not (Test-Path dist\Scribe\Scribe.exe)) { throw "dist\Scribe\Scribe.exe missing: run packaging\build.ps1 first" }
$layout = Join-Path $PWD "build\msix-layout"
if (Test-Path $layout) { Remove-Item $layout -Recurse -Force }
New-Item -ItemType Directory -Force $layout | Out-Null
Copy-Item dist\Scribe\* $layout -Recurse
# The App Certification Kit flags archive files in a package: ship the word list unpacked.
$gz = Join-Path $layout "_internal\scribe\data\words.txt.gz"
if (Test-Path $gz) {
  python -c "import gzip,shutil,sys; shutil.copyfileobj(gzip.open(sys.argv[1],'rb'), open(sys.argv[2],'wb'))" $gz ($gz -replace '\.gz$', '')
  if ($LASTEXITCODE -ne 0) { throw "could not unpack the word list" }
  Remove-Item $gz
}
python packaging\make_msix_assets.py (Join-Path $layout "Assets")
if ($LASTEXITCODE -ne 0) { throw "logo generation failed" }
Move-Item -Force (Join-Path $layout "StoreListing-300x300.png") (Join-Path $PWD "StoreListing-300x300.png")

function Esc($s) { [System.Security.SecurityElement]::Escape($s) }
$m = Get-Content packaging\msix\AppxManifest.xml.in -Raw
$m = $m.Replace("@IDENTITY_NAME@", (Esc $idName)).Replace("@PUBLISHER@", (Esc $publisher))
$m = $m.Replace("@PUBLISHER_DISPLAY_NAME@", (Esc $pubDisplay)).Replace("@DISPLAY_NAME@", (Esc $display))
$m = $m.Replace("@VERSION@", $version)
if ($m -match "@[A-Z_]+@") { throw "unfilled placeholder in AppxManifest.xml" }
if ($m -match 'Name="allowElevation"') { throw "the manifest must not ask for elevation" }
$null = [xml]$m  # well-formed?
[System.IO.File]::WriteAllText((Join-Path $layout "AppxManifest.xml"), $m, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "Identity Name=$idName Publisher=$publisher Version=$version"

# resources.pri, so Windows picks the scale-200 / targetsize logos. If MakePri fails, pack the plain
# scale-100 logos only (the manifest names those, so the package is still complete).
$pri = Join-Path $bin "makepri.exe"
$priOk = $false
if (Test-Path $pri) {
  $cfg = Join-Path $PWD "build\priconfig.xml"
  & $pri createconfig /cf $cfg /dq en-US /pv 10.0.0 /o | Out-Host
  # Index only the logos + manifest (not the ~260 app files), from a small copy of them.
  $priRoot = Join-Path $PWD "build\pri-root"
  if (Test-Path $priRoot) { Remove-Item $priRoot -Recurse -Force }
  New-Item -ItemType Directory -Force $priRoot | Out-Null
  Copy-Item (Join-Path $layout "Assets") $priRoot -Recurse
  Copy-Item (Join-Path $layout "AppxManifest.xml") $priRoot
  if ($LASTEXITCODE -eq 0) {
    & $pri new /pr $priRoot /cf $cfg /mn (Join-Path $priRoot "AppxManifest.xml") /of (Join-Path $layout "resources.pri") /o | Out-Host
    $priOk = ($LASTEXITCODE -eq 0) -and (Test-Path (Join-Path $layout "resources.pri"))
  }
}
if (-not $priOk) {
  Write-Host "::warning::MakePri failed or missing: packing scale-100 logos only"
  Get-ChildItem (Join-Path $layout "Assets") -Filter "*.*-*.png" | Remove-Item -Force
  Remove-Item (Join-Path $layout "resources.pri") -ErrorAction SilentlyContinue
}

$out = Join-Path $PWD "Scribe-Windows.msix"
if (Test-Path $out) { Remove-Item $out }
& (Join-Path $bin "makeappx.exe") pack /d $layout /p $out /h SHA256 /o | Out-Host
if ($LASTEXITCODE -ne 0) { throw "MakeAppx pack failed" }
Get-Item $out | Select-Object Name, Length | Format-List
@{ identity_name = $idName; publisher = $publisher; publisher_display_name = $pubDisplay; display_name = $display;
   version = $version; resources_pri = $priOk; placeholder_identity = ($publisher -eq "CN=SCRIBE-PLACEHOLDER");
   bytes = (Get-Item $out).Length; sdk = $bin } | ConvertTo-Json | Set-Content ci-out\msix-build.json
