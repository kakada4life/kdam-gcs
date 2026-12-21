; KDAM GCS Windows installer (Inno Setup 6).
; Built by CI after `flutter build windows --release`:
;   iscc /DAppVersion=1.0.0 windows\installer\kdam_gcs.iss
; Per-user install, no admin rights: %LOCALAPPDATA%\Programs\KDAM GCS, the
; same folder the app's own "Add to Start menu" uses (lib/services/installer.dart).

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
#define AppName "KDAM GCS"
#define AppExe "kdam_gcs.exe"
#define BuildDir "..\..\build\windows\x64\runner\Release"

[Setup]
AppId={{9446A907-C4FE-4B35-97FB-F4013B6F6852}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher=kakada4life
AppPublisherURL=https://github.com/kakada4life/kdam-gcs
DefaultDirName={autopf}\{#AppName}
DisableProgramGroupPage=yes
DisableDirPage=auto
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=..\..\build\installer
OutputBaseFilename=KDAM_GCS_Setup
SetupIconFile=..\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#AppExe}
UninstallDisplayName={#AppName}
LicenseFile=..\..\LICENSE
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#BuildDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
; Start menu entry: this is what makes the app show up in Windows search
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\{#AppExe}"; WorkingDir: "{app}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExe}"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#AppExe}"; Description: "{cm:LaunchProgram,{#AppName}}"; Flags: nowait postinstall skipifsilent

[UninstallDelete]
; left over if the app's own self-install was used before
Type: files; Name: "{userdesktop}\{#AppName}.lnk"

[Registry]
; remove the entry written by the app's own self-install, if any, so
; "Apps & features" doesn't list KDAM GCS twice
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Uninstall\KDAM GCS"; Flags: deletekey dontcreatekey
