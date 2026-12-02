; Scribe for Windows: PER-USER installer. Never asks for administrator rights.
;  - PrivilegesRequired=lowest: no UAC prompt; installs only for the current user.
;  - Installs to %LOCALAPPDATA%\Programs\Scribe ({userpf} = that folder when not elevated).
;  - Shortcuts in the user's Start menu; uninstall entry under HKCU (Inno does this for "lowest").
;  - No services, drivers, firewall rules, HKLM keys or Program Files.
; CI (tests/check_no_admin.py) fails if any of this changes.
#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif

[Setup]
AppId={{6E0A1D53-6B0E-4C55-9A8C-2F4E3B7C9D10}
AppName=Scribe
AppVersion={#AppVersion}
AppVerName=Scribe {#AppVersion} (preview)
AppPublisher=Scribe
DefaultDirName={userpf}\Scribe
DefaultGroupName=Scribe
DisableProgramGroupPage=yes
DisableDirPage=yes
PrivilegesRequired=lowest
OutputDir=..
OutputBaseFilename=Scribe-Windows-Setup
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
UninstallDisplayIcon={app}\Scribe.exe
SetupIconFile=Scribe.ico
CloseApplications=yes
RestartApplications=no

[Tasks]
Name: "startup"; Description: "Start Scribe when I sign in"; Flags: unchecked
Name: "desktopicon"; Description: "Create a desktop shortcut"; Flags: unchecked

[Files]
Source: "..\dist\Scribe\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{userprograms}\Scribe"; Filename: "{app}\Scribe.exe"
Name: "{userdesktop}\Scribe"; Filename: "{app}\Scribe.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "Scribe"; ValueData: """{app}\Scribe.exe"" --background"; Tasks: startup; Flags: uninsdeletevalue

[Run]
Filename: "{app}\Scribe.exe"; Description: "Start Scribe now"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{cmd}"; Parameters: "/c taskkill /im Scribe.exe /f"; Flags: runhidden; RunOnceId: "StopScribe"
