; HarmonicBus Windows installer (Inno Setup 6.7+).
;
; Build through scripts\build-windows.ps1, which passes RepoRoot / SourceDir /
; OutputDir / AppVersion as absolute paths. Running ISCC on this file directly
; also works: defaults below assume the repository layout and relative paths
; from scripts\.

#ifndef RepoRoot
  #define RepoRoot ".."
#endif
#ifndef SourceDir
  #define SourceDir RepoRoot + "\app\build\windows\x64\runner\Release"
#endif
#ifndef OutputDir
  #define OutputDir RepoRoot + "\dist"
#endif
#ifndef AppVersion
  #define AppVersion "0.1.0"
#endif
; Directory holding the app-local VC++ runtime DLLs. build-windows.ps1 passes
; an absolute path located in the Visual Studio installation; when the define
; is absent or the directory is missing, the installer is still built but
; relies on a machine-wide VC++ Redistributable being present.
#ifndef CrtDir
  #define CrtDir ""
#endif
#define HaveCrt (CrtDir != "") && DirExists(CrtDir + "\")
#if HaveCrt && (!FileExists(CrtDir + "\vcruntime140.dll") || !FileExists(CrtDir + "\msvcp140.dll") || !FileExists(CrtDir + "\vcruntime140_1.dll"))
  #error "CrtDir is set but the VC++ runtime DLLs are not all present: " + CrtDir
#endif

#define AppName "HarmonicBus"
#define AppExeName "harmonic_bus.exe"
#define AppPublisher "HarmonicBus Project"

#if !FileExists(SourceDir + "\" + AppExeName)
  #error "Windows release bundle not found: " + SourceDir + ". Run scripts\build-windows.ps1 (or flutter build windows --release) first."
#endif
#if !FileExists(RepoRoot + "\scripts\innosetup\ChineseSimplified.isl")
  #error "Missing scripts\innosetup\ChineseSimplified.isl (Inno Setup Chinese translation)."
#endif

[Setup]
; Fixed identity: upgrades must reuse this AppId or they install side by side.
AppId={{E395DF7E-62AB-4CF1-A686-F2D661F27868}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher={#AppPublisher}
VersionInfoVersion={#AppVersion}
VersionInfoDescription={#AppName} Setup
VersionInfoProductName={#AppName}
VersionInfoCompany={#AppPublisher}
VersionInfoCopyright=Copyright (C) 2026 {#AppPublisher}
VersionInfoOriginalFileName=HarmonicBus-Setup.exe
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
AllowNoIcons=yes
; Flutter Windows desktop builds are x64 only; ARM64 is out of scope for v1.
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
PrivilegesRequired=admin
PrivilegesRequiredOverridesAllowed=commandline dialog
OutputDir={#OutputDir}
OutputBaseFilename=HarmonicBus-Setup
SetupIconFile={#RepoRoot}\app\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#AppExeName}
UninstallDisplayName={#AppName}
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
; The tray-resident app keeps the exe open; Restart Manager asks Windows to
; close it before upgrading, and we do not relaunch it behind the user's back.
CloseApplications=yes
RestartApplications=no
UsePreviousAppDir=yes
; No AppMutex: the app creates no named mutex (checked: nothing in
; app\windows, app\lib or crates calls CreateMutex). Restart Manager via
; CloseApplications is what actually detects/ closes the running tray app
; during an upgrade.

[Languages]
; Chinese first => default language. English kept as a fallback.
Name: "zh"; MessagesFile: "{#RepoRoot}\scripts\innosetup\ChineseSimplified.isl"
Name: "en"; MessagesFile: "compiler:Default.isl"

[CustomMessages]
zh.CreateDesktopIcon=创建桌面快捷方式
zh.LaunchApp=立即运行 {#AppName}
zh.UninstallShortcut=卸载 {#AppName}
zh.LaunchAppDesc=运行 {#AppName}（可稍后从开始菜单启动）
zh.AdditionalIcons=附加任务：
en.CreateDesktopIcon=Create a desktop shortcut
en.LaunchApp=Launch {#AppName}
en.UninstallShortcut=Uninstall {#AppName}
en.LaunchAppDesc=Start {#AppName} now (you can also launch it later from the Start menu)
en.AdditionalIcons=Additional shortcuts:

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
; Whole Flutter release bundle: exe, hb_bridge.dll, plugin DLLs and data\.
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
; App-local VC++ runtime. harmonic_bus.exe, the two plugin DLLs and
; hb_bridge.dll import MSVCP140/VCRUNTIME140/VCRUNTIME140_1; a clean Windows
; install has none of them, so without this the app dies at load time with
; "missing VCRUNTIME140.dll". App-local deployment (next to the exe) is
; allowed by the MSVC redistributable terms and avoids requiring admin-rights
; vc_redist installation or a reboot.
#if HaveCrt
Source: "{#CrtDir}\msvcp140.dll";   DestDir: "{app}"; Flags: ignoreversion
Source: "{#CrtDir}\vcruntime140.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#CrtDir}\vcruntime140_1.dll"; DestDir: "{app}"; Flags: ignoreversion
#endif

[Icons]
Name: "{autoprograms}\{#AppName}\{#AppName}"; Filename: "{app}\{#AppExeName}"; WorkingDir: "{app}"; IconFilename: "{app}\{#AppExeName}"
Name: "{autoprograms}\{#AppName}\{cm:UninstallShortcut}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExeName}"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#AppExeName}"; Description: "{cm:LaunchApp}"; Flags: nowait postinstall skipifsilent

[UninstallDelete]
; Flutter may leave crash dumps or generated cache next to the exe; do not
; touch %APPDATA% settings on uninstall.
Type: filesandordirs; Name: "{app}\data\flutter_assets"
