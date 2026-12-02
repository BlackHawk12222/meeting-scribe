# Builds dist\Scribe (folder with Scribe.exe), Scribe-Windows.zip (portable, per user) and, if Inno
# Setup is installed, Scribe-Windows-Setup.exe (per-user installer, no admin).
# Run from the windows\ folder:  powershell -ExecutionPolicy Bypass -File packaging\build.ps1
$ErrorActionPreference = "Stop"
python packaging\make_icon.py
python packaging\make_version_info.py
pyinstaller --noconfirm --clean packaging\Scribe.spec
if ($LASTEXITCODE -ne 0) { throw "pyinstaller failed" }
Copy-Item README.txt, NOTICE.txt dist\Scribe\
# Trim Qt pieces Scribe never uses (software OpenGL fallback and translations).
Get-ChildItem dist\Scribe -Recurse -Include opengl32sw.dll, Qt6Pdf*.dll, Qt6Quick*.dll, Qt6Qml*.dll, Qt6VirtualKeyboard*.dll -ErrorAction SilentlyContinue | Remove-Item -Force
Get-ChildItem dist\Scribe -Recurse -Directory -Filter translations -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force
if (Test-Path Scribe-Windows.zip) { Remove-Item Scribe-Windows.zip }
Compress-Archive -Path dist\Scribe -DestinationPath Scribe-Windows.zip -CompressionLevel Optimal
Get-Item Scribe-Windows.zip | Select-Object Name, Length
$iscc = @("${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe", "$env:ProgramFiles\Inno Setup 6\ISCC.exe", "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
if ($iscc) {
  $ver = (Get-Content packaging\version_info.txt | Select-String "ProductVersion', '([^']+)'").Matches[0].Groups[1].Value
  & $iscc /Qp "/DAppVersion=$ver" packaging\Scribe.iss
  if ($LASTEXITCODE -ne 0) { throw "Inno Setup failed" }
  Get-Item Scribe-Windows-Setup.exe | Select-Object Name, Length
} else {
  Write-Host "Inno Setup not found: skipping the installer (the portable zip is the main download)."
}
