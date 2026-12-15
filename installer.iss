; ============================================================================
; Palm Vibe - Inno Setup Installer Script
; ============================================================================

#define MyAppName "Palm Vibe"
#define MyAppVersion "1.0.10"
#define MyAppPublisher "Palm Vibe"
#define MyAppExeName "palm_vibe.exe"
#define MyAppId "{{8F4B9A2E-6C3D-4E1B-9A7F-2D5C8E1B4A90}"
#define BuildDir "build\windows\x64\runner\Release"
#define IconPath "windows\runner\resources\app_icon.ico"

[Setup]
; Fixed AppId ensures updates & reinstalls overwrite the existing installation cleanly
AppId={#MyAppId}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppVerName={#MyAppName} {#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
; Non-admin per-user install by default (switch to 'admin' if you prefer Program Files)
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
OutputDir=build\installer
OutputBaseFilename=PalmVibe_Setup_v{#MyAppVersion}
; Your logo for the setup .exe, wizard window, and Control Panel uninstall entry
SetupIconFile={#IconPath}
UninstallDisplayIcon={app}\{#MyAppExeName}
WizardStyle=modern
WizardResizable=no
; Automatically close running instances during install/update and uninstall
CloseApplications=force
CloseApplicationsFilter=*.exe,*.dll
RestartApplications=yes
Compression=lzma2/ultra64
SolidCompression=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
; Main executable
Source: "{#BuildDir}\{#MyAppExeName}"; DestDir: "{app}"; Flags: ignoreversion
; All Flutter & plugin DLLs (media_kit, firebase, window_manager, etc.)
Source: "{#BuildDir}\*.dll"; DestDir: "{app}"; Flags: ignoreversion
; Flutter assets, fonts, and ICU data
Source: "{#BuildDir}\data\*"; DestDir: "{app}\data"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; IconFilename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "{cm:LaunchProgram,{#StringChange(MyAppName, '&', '&&')}}"; Flags: nowait postinstall skipifsilent

[UninstallDelete]
; Clean up temporary runtime files if any were created in {app}
Type: filesandordirs; Name: "{app}\data"

[Code]
// Force-close Palm Vibe if it is still running before files are copied or uninstalled
procedure CloseRunningApp();
var
  ResultCode: Integer;
begin
  Exec('taskkill.exe', '/F /IM {#MyAppExeName} /T', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  Sleep(400);
end;

function InitializeSetup(): Boolean;
begin
  CloseRunningApp();
  Result := True;
end;

function InitializeUninstall(): Boolean;
begin
  CloseRunningApp();
  Result := True;
end;
