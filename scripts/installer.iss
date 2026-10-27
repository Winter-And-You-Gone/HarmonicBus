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

[Code]
// Inbound firewall rules are part of "it just works": the receiver must
// accept TCP 46000 (control), UDP 46001 (audio), UDP 46002 (broadcast
// discovery) and UDP 5353 (mDNS) from other LAN devices. Windows requires
// elevation for this, and the installer already has it — adding the rules
// here means the user never runs netsh or answers a second UAC prompt.
// Rule names are fixed so upgrades replace instead of accumulate; uninstall
// removes exactly these four.
const
  FwTcpControl = 'HarmonicBus TCP 46000';
  FwUdpAudio = 'HarmonicBus UDP 46001';
  FwUdpDiscovery = 'HarmonicBus UDP 46002';
  FwUdpMdns = 'HarmonicBus mDNS 5353';

procedure ExecNetsh(Params: String);
var
  ResultCode: Integer;
begin
  // Failure (e.g. a per-user install without elevation) is non-fatal: the
  // app still works when Windows prompts on first listen, or when the user
  // later runs scripts\diagnose.ps1 -Fix.
  Exec(ExpandConstant('{sys}\netsh.exe'), Params, '', SW_HIDE,
    ewWaitUntilTerminated, ResultCode);
end;

procedure AddFirewallRule(Name, Proto: String; Port: Integer);
begin
  ExecNetsh('advfirewall firewall delete rule name="' + Name + '"');
  ExecNetsh('advfirewall firewall add rule name="' + Name +
    '" dir=in action=allow protocol=' + Proto + ' localport=' + IntToStr(Port) +
    ' profile=any');
end;

procedure AddFirewallRules();
begin
  AddFirewallRule(FwTcpControl, 'TCP', 46000);
  AddFirewallRule(FwUdpAudio, 'UDP', 46001);
  AddFirewallRule(FwUdpDiscovery, 'UDP', 46002);
  AddFirewallRule(FwUdpMdns, 'UDP', 5353);
end;

procedure RemoveFirewallRules();
begin
  ExecNetsh('advfirewall firewall delete rule name="' + FwTcpControl + '"');
  ExecNetsh('advfirewall firewall delete rule name="' + FwUdpAudio + '"');
  ExecNetsh('advfirewall firewall delete rule name="' + FwUdpDiscovery + '"');
  ExecNetsh('advfirewall firewall delete rule name="' + FwUdpMdns + '"');
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep = ssPostInstall then
    AddFirewallRules();
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
    RemoveFirewallRules();
end;
