; CashierA Windows installer (Inno Setup 6, https://jrsoftware.org/isinfo.php).
;
; 1. flutter build windows --release --dart-define-from-file=config/prod.json
; 2. iscc /DAppVersion=0.2.0 app\windows\installer\cashiera.iss
;    (run from the repository root; output: app\build\installer\)
;
; The terminal keeps its data in the user's AppData folder, so reinstalling or
; upgrading keeps the local database, the pairing and the printer settings.

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
#define AppName "CashierA"
#define BuildDir "..\..\build\windows\x64\runner\Release"

[Setup]
AppId={{0B62C5D7-B1C3-499C-8AE9-7BDDFDB6AA6A}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher=CashierA
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
OutputDir=..\..\build\installer
OutputBaseFilename=CashierA-Setup-{#AppVersion}
Compression=lzma2
SolidCompression=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
WizardStyle=modern
PrivilegesRequiredOverridesAllowed=dialog
CloseApplications=yes

[Languages]
; Indonesian.isl is not bundled in a stock Inno Setup 6 install; include it
; only when present on the build machine and always fall back to Default.isl.
#if FileExists(CompilerPath + "Languages\Indonesian.isl")
Name: "indonesian"; MessagesFile: "compiler:Languages\Indonesian.isl"
#endif
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
Source: "{#BuildDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\cashiera.exe"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\cashiera.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\cashiera.exe"; Description: "{cm:LaunchProgram,{#AppName}}"; Flags: nowait postinstall skipifsilent

[Code]
// Flutter Windows builds depend on the Microsoft Visual C++ 2015-2022
// Redistributable (x64) (vcruntime140.dll). Warn interactive installers if it
// is missing so the operator knows to install it before launching CashierA.
function HasVcRedistX64(): Boolean;
var
  Installed: Cardinal;
begin
  Result :=
    (RegQueryDWordValue(HKLM64, 'SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64', 'Installed', Installed) and (Installed = 1)) or
    FileExists(ExpandConstant('{sys}\vcruntime140.dll'));
end;

function InitializeSetup(): Boolean;
begin
  Result := True;
  if not WizardSilent() and not HasVcRedistX64() then
  begin
    if MsgBox(
      'CashierA requires the Microsoft Visual C++ 2015-2022 Redistributable (x64) (vcruntime140.dll), which was not detected on this PC.' + #13#10#13#10 +
      'Please install it from https://aka.ms/vs/17/release/vc_redist.x64.exe before running CashierA.' + #13#10#13#10 +
      'Continue installing CashierA anyway?',
      mbConfirmation, MB_YESNO
    ) = IDNO then
    begin
      Result := False;
    end;
  end;
end;
