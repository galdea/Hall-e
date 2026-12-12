#ifndef AppVersion
  #error AppVersion is required; build using windows/scripts/package.ps1
#endif
#ifndef PublishDir
  #define PublishDir "..\artifacts\publish\win-x64"
#endif
#ifndef OutputDir
  #define OutputDir "..\artifacts\release"
#endif

[Setup]
AppId={{73E8F867-FEB9-4C58-976C-9B653C832A61}
AppName=Imba-Context
AppVersion={#AppVersion}
AppPublisher=IMBA
AppPublisherURL=https://hall-e.pages.dev
AppSupportURL=https://github.com/galdea/Hall-e/issues
AppUpdatesURL=https://hall-e.pages.dev
DefaultDirName={localappdata}\Programs\Imba-Context
DefaultGroupName=Imba-Context
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64os
ArchitecturesInstallIn64BitMode=x64os
MinVersion=10.0.22000
OutputDir={#OutputDir}
OutputBaseFilename=Imba-Context-{#AppVersion}-windows-x64-setup
SetupIconFile=..\HallE.Windows\Assets\imba-context.ico
UninstallDisplayIcon={app}\Imba-Context.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
LicenseFile=..\..\LICENSE
CloseApplications=yes
RestartApplications=no
Uninstallable=yes
UninstallDisplayName=Imba-Context

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
Name: "spanish"; MessagesFile: "compiler:Languages\Spanish.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
Source: "{#PublishDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Imba-Context"; Filename: "{app}\Imba-Context.exe"; WorkingDir: "{app}"
Name: "{autodesktop}\Imba-Context"; Filename: "{app}\Imba-Context.exe"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{app}\Imba-Context.exe"; Description: "{cm:LaunchProgram,Imba-Context}"; Flags: nowait postinstall skipifsilent

; Deliberately no UninstallDelete entries: recordings, notes, and credentials
; live outside {app} and survive an uninstall or an in-place update.
