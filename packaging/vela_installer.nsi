; Vela 单文件安装器（NSIS 3.10，免管理员，中文界面）
;
; 构建（Git Bash 下必须禁用 MSYS 路径转换；推荐直接运行
; packaging/package_windows.ps1，由它注入全部 /D 参数）：
;   MSYS2_ARG_CONV_EXCL='*' makensis.exe /V3 /INPUTCHARSET UTF8 \
;     /DPAYLOAD_DIR="<staging/Vela>" \
;     /DOUTPUT_FILE="<output-dir>/Vela-Setup-1.0.0.exe" \
;     /DPAYLOAD_SIZE_KB=<kb> \
;     /DAPP_VERSION=1.0.0 \
;     /DAPP_VERSION_QUAD=1.0.0.0 \
;     packaging/vela_installer.nsi
;
; 约束：
; - 仅按当前用户安装到 $LOCALAPPDATA\Programs\Vela，不触发 UAC。
; - 卸载删除安装目录、快捷方式及本安装器登记的当前用户注册表项；
;   %LOCALAPPDATA%\Vela（观看记录与用户弹幕）永远保留。
; - 静默安装预检失败时不弹窗，退出码 2 并写入 %TEMP%\vela_setup_precheck.log。
; - APP_VERSION / APP_VERSION_QUAD / OUTPUT_FILE 均可由 /D 覆盖；
;   APP_VERSION_QUAD 必须是四段纯数字（NSIS VIProductVersion 限制）。
; - ICON_FILE 默认指向 Flutter runner 的应用图标（相对本脚本目录）；
;   package_windows.ps1 会传入绝对路径。安装器/卸载器 exe 与欢迎页统一用它。

Unicode true
RequestExecutionLevel user
SetCompressor /SOLID lzma

!include "MUI2.nsh"
!include "LogicLib.nsh"
!include "x64.nsh"
!include "WinVer.nsh"
!include "FileFunc.nsh"

!ifndef PAYLOAD_DIR
  !error "缺少 /DPAYLOAD_DIR=<staging 目录>"
!endif
!ifndef PAYLOAD_SIZE_KB
  !define PAYLOAD_SIZE_KB 0
!endif
; Embed only the packaged paths. The same list drives preflight and uninstall.
!tempfile VELA_PAYLOAD_LIST
!system 'pwsh -NoProfile -File "vela_payload.ps1" -Payload "${PAYLOAD_DIR}" -IncludeFile "${VELA_PAYLOAD_LIST}"' = 0
!include "${VELA_PAYLOAD_LIST}"
!delfile "${VELA_PAYLOAD_LIST}"
!ifndef APP_VERSION
  !define APP_VERSION "1.0.0"
!endif
!ifndef APP_VERSION_QUAD
  !define APP_VERSION_QUAD "1.0.0.0"
!endif
!ifndef OUTPUT_FILE
  !define OUTPUT_FILE "Vela-Setup-${APP_VERSION}.exe"
!endif
!ifndef ICON_FILE
  !define ICON_FILE "..\apps\vela_desktop\windows\runner\resources\app_icon.ico"
!endif

!define APP_NAME "Vela"
!define APP_PUBLISHER "Moonhan2025"
!define APP_EXE "vela_desktop.exe"
!define UNINST_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\Vela"
!define VIDEO_PROGID "Vela.Video"
!define VIDEO_CLASS "Software\Classes\${VIDEO_PROGID}"
!define CAPABILITIES "Software\Vela\Capabilities"
!define PENDING_KEY "Software\Vela\PendingInstall"

Var UpdateTarget
Var UpdateProtocol
Var UpdateFailure
Var UpdateSid

Name "${APP_NAME}"
OutFile "${OUTPUT_FILE}"
InstallDir "$LOCALAPPDATA\Programs\${APP_NAME}"
InstallDirRegKey HKCU "${UNINST_KEY}" "InstallLocation"
; Pass a root supplied via /D= through to CheckOwnedDirectory. Otherwise NSIS
; silently substitutes the default directory instead of returning error 2.
AllowRootDirInstall true

ShowInstDetails show
ShowUninstDetails show

VIProductVersion "${APP_VERSION_QUAD}"
VIAddVersionKey "Comments" "VELAUPDATE2"
VIAddVersionKey "ProductName" "${APP_NAME}"
VIAddVersionKey "CompanyName" "${APP_PUBLISHER}"
VIAddVersionKey "FileDescription" "Vela 安装程序"
VIAddVersionKey "FileVersion" "${APP_VERSION}"
VIAddVersionKey "ProductVersion" "${APP_VERSION}"
VIAddVersionKey "LegalCopyright" "MIT License"

!define MUI_ABORTWARNING
; v0.7.2: installer/uninstaller exe + welcome page use the shipped app icon
; instead of the NSIS default. Both must resolve to the same multi-size ICO.
!define MUI_ICON "${ICON_FILE}"
!define MUI_UNICON "${ICON_FILE}"
!define MUI_WELCOMEPAGE_TITLE "欢迎安装 Vela ${APP_VERSION}"
!define MUI_WELCOMEPAGE_TEXT "Vela 是片源无关、弹幕永存、支持 AnimeJaNai 超分与 RIFE 补帧的看番播放器。$\r$\n$\r$\n安装到当前用户目录，无需管理员权限。观看记录与用户弹幕保存在 %LOCALAPPDATA%\Vela，卸载时不会删除。"
!define MUI_FINISHPAGE_RUN "$INSTDIR\${APP_EXE}"
!define MUI_FINISHPAGE_RUN_TEXT "启动 Vela"
!define MUI_FINISHPAGE_TITLE "Vela 安装完成"
!define MUI_FINISHPAGE_TEXT "Vela ${APP_VERSION} 已安装到：$\r$\n$INSTDIR$\r$\n$\r$\n观看记录保存在 %LOCALAPPDATA%\Vela，卸载时保留。"
!define MUI_UNCONFIRMPAGE_TEXT_TOP "将删除 Vela 的程序文件、桌面与开始菜单快捷方式、卸载登记项。$\r$\n你的观看记录与用户弹幕（%LOCALAPPDATA%\Vela）会保留。"

!ifdef VELA_UI_DIR
  !addplugindir /x86-unicode "${VELA_UI_DIR}"
  ManifestDPIAware true
  Var VelaUI
  !define MUI_PAGE_CUSTOMFUNCTION_SHOW VelaShowWelcome
  !define MUI_PAGE_CUSTOMFUNCTION_LEAVE VelaWelcomeOptions
!endif
!insertmacro MUI_PAGE_WELCOME
!define MUI_PAGE_CUSTOMFUNCTION_PRE SkipUpdateDirectoryPage
!insertmacro MUI_PAGE_DIRECTORY
!ifdef VELA_UI_DIR
  !define MUI_PAGE_CUSTOMFUNCTION_PRE SkipVelaComponents
!endif
!insertmacro MUI_PAGE_COMPONENTS
!ifdef VELA_UI_DIR
  !define MUI_PAGE_CUSTOMFUNCTION_SHOW VelaShowProgress
  !define MUI_PAGE_CUSTOMFUNCTION_LEAVE VelaLeaveProgress
!endif
!insertmacro MUI_PAGE_INSTFILES
!ifdef VELA_UI_DIR
  !define MUI_PAGE_CUSTOMFUNCTION_SHOW VelaShowFinish
!endif
!define MUI_PAGE_CUSTOMFUNCTION_PRE SkipControlledFinish
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

!insertmacro MUI_LANGUAGE "SimpChinese"

!macro PrecheckFail MESSAGE
  ClearErrors
  FileOpen $9 "$TEMP\vela_setup_precheck.log" a
  ${IfNot} ${Errors}
    ClearErrors
    FileSeek $9 0 END
    ${IfNot} ${Errors}
      FileWriteUTF16LE /BOM $9 "${MESSAGE}$\r$\n"
    ${EndIf}
    FileClose $9
  ${EndIf}
  ${If} $UpdateProtocol == 2
    SetErrorLevel $UpdateFailure
    ${IfNot} ${Silent}
      MessageBox MB_ICONSTOP "${MESSAGE}"
    ${EndIf}
    Quit
  ${EndIf}
  ${If} ${Silent}
    SetErrorLevel 2
    Quit
  ${Else}
    MessageBox MB_ICONSTOP "${MESSAGE}"
    SetErrorLevel 2
    Abort
  ${EndIf}
!macroend

Function SkipControlledFinish
  ; The original non-elevated helper is the only relaunch owner.
  ${If} $UpdateProtocol == 2
    Abort
  ${EndIf}
FunctionEnd

Function CheckUpdateAccount
  ; Compare the actual token user with the original non-elevated account.
  StrCpy $0 ""
  System::Call 'advapi32::OpenProcessToken(p -1, i 8, *p .r1) i.r2'
  StrCmp $2 0 accountDone
  System::Alloc 256
  Pop $3
  System::Call 'advapi32::GetTokenInformation(p r1, i 1, p r3, i 256, *i .r4) i.r2'
  System::Call 'kernel32::CloseHandle(p r1)'
  StrCmp $2 0 releaseToken
  System::Call '*$3(p .r4)'
  System::Call 'advapi32::ConvertSidToStringSidW(p r4, *p .r1) i.r2'
  StrCmp $2 0 releaseToken
  System::Call '*$1(&w128 .r0)'
  System::Call 'kernel32::LocalFree(p r1)'
  releaseToken:
  System::Free $3
  accountDone:
  ${If} $0 == ""
  ${OrIf} $0 != $UpdateSid
    !insertmacro PrecheckFail "更新账户已变更，请使用原安装账户。"
  ${EndIf}
FunctionEnd

Function .onInit
  SetShellVarContext current

  ${IfNot} ${RunningX64}
    !insertmacro PrecheckFail "预检失败：Vela 仅支持 64 位 Windows。"
  ${EndIf}

  ${IfNot} ${AtLeastWin10}
    !insertmacro PrecheckFail "预检失败：Vela 需要 Windows 10 或更高版本。"
  ${EndIf}

  ${DisableX64FSRedirection}
  IfFileExists "$WINDIR\System32\vulkan-1.dll" vulkan_ok
  ${EnableX64FSRedirection}
  !insertmacro PrecheckFail "预检失败：显卡驱动不支持 Vulkan，Vela 无法播放。请安装或更新显卡驱动（NVIDIA / AMD / Intel）后重试。"

vulkan_ok:
  ${EnableX64FSRedirection}
  ${GetParameters} $0
  ClearErrors
  ${GetOptions} $0 "/VELAUPDATE2" $1
  ${IfNot} ${Errors}
    StrCpy $UpdateProtocol 2
    StrCpy $UpdateFailure 23
    StrCpy $UpdateTarget "$INSTDIR"
    ${GetOptions} $0 "/SID=" $UpdateSid
    Call CheckUpdateAccount
    Call CheckUpdateTarget
  ${Else}
    ReadEnvStr $UpdateTarget "VELA_UPDATE_TARGET"
    ${If} $UpdateTarget != ""
      System::Call 'kernel32::SetEnvironmentVariableW(w "VELA_UPDATE_TARGET", p 0)'
      StrCpy $INSTDIR $UpdateTarget
      Call CheckUpdateTarget
    ${EndIf}
  ${EndIf}
FunctionEnd

Function SkipUpdateDirectoryPage
  !ifdef VELA_UI_DIR
    Call SkipVelaComponents
  !endif
  ${If} $UpdateTarget != ""
    Abort
  ${EndIf}
FunctionEnd

Function CheckUpdateTarget
  ${If} $UpdateProtocol == 2
    StrCpy $UpdateFailure 23
    ${IfNot} ${FileExists} "$INSTDIR\uninstall.exe"
    ${OrIfNot} ${FileExists} "$INSTDIR\${APP_EXE}"
      !insertmacro PrecheckFail "安装目标已变更。"
    ${EndIf}
  ${EndIf}
  ${If} $UpdateTarget != ""
    ReadRegStr $0 HKCU "${UNINST_KEY}" "InstallLocation"
    ${If} $0 != ""
      GetFullPathName $0 "$0"
    ${EndIf}
    ${If} $0 != $UpdateTarget
    ${OrIf} $INSTDIR != $UpdateTarget
      !insertmacro PrecheckFail "预检失败：Vela 的安装位置已更改，请重新发起更新。"
    ${EndIf}
  ${EndIf}

  ; Recheck when the interactive wizard enters the write section too.
  FindWindow $0 "VELA_RUNNER_WIN32_WINDOW"
  ${If} $0 != 0
    StrCpy $UpdateFailure 21
    !insertmacro PrecheckFail "预检失败：请先关闭正在运行的 Vela，再继续安装。"
  ${EndIf}
FunctionEnd

Function .onInstFailed
  ${If} $UpdateProtocol == 2
    SetErrorLevel $UpdateFailure
  ${Else}
    SetErrorLevel 2
  ${EndIf}
FunctionEnd

Function CheckManagedAccess
  ; OPEN_EXISTING with GENERIC_WRITE, shared reads only. Never truncate.
  System::Call 'kernel32::CreateFileW(w r5, i 0x40000000, i 1, p 0, i 3, i 0x00200000, p 0) p.r7 ?e'
  Pop $8
  ${If} $7 != -1
    System::Call 'kernel32::CloseHandle(p r7)'
    Return
  ${EndIf}
  ${If} $8 == 5
    StrCpy $UpdateFailure 20
    !insertmacro PrecheckFail "程序文件访问权限不足。"
  ${ElseIf} $8 == 32
  ${OrIf} $8 == 33
    StrCpy $UpdateFailure 21
    !insertmacro PrecheckFail "程序文件被占用。"
  ${Else}
    StrCpy $UpdateFailure 22
    !insertmacro PrecheckFail "无法写入程序文件。"
  ${EndIf}
FunctionEnd

; Both wizards, /D= and /S converge in SecInstall. A copied uninstaller
; (or _?= override) must never remove an unrelated directory.
!macro TargetGuard PREFIX
Function ${PREFIX}CheckPayloadEntry
  System::Call 'kernel32::GetFileAttributesW(w r5) i.r7 ?e'
  Pop $8
  ${If} $7 == -1
    StrCmp $8 2 allowed
    StrCmp $8 3 allowed
  ${Else}
    IntOp $7 $7 & 0x410
    !if "${PREFIX}" == ""
      ${If} $UpdateProtocol == 2
      ${AndIf} $7 == 0
      ${AndIf} $6 == 0
        Call CheckManagedAccess
        Goto allowed
      ${EndIf}
    !endif
    StrCmp $7 $6 allowed
  ${EndIf}
  !insertmacro PrecheckFail "目录保护：路径存在重解析点、类型不匹配或不可访问。"
  allowed:
FunctionEnd

Function ${PREFIX}CheckOwnedDirectory
  ; NSIS GetFullPathName can fail for a directory that does not yet exist.
  StrCpy $1 "$INSTDIR"
  System::Call 'kernel32::GetFullPathNameW(w r1, i ${NSIS_MAX_STRLEN}, w .r4, p 0) i.r2'
  ${If} $2 == 0
  ${OrIf} $2 >= ${NSIS_MAX_STRLEN}
  ${OrIf} $4 == ""
    Goto unsafe
  ${EndIf}
  StrCpy $1 "$4"
  ; Inspect even the ancestors of a not-yet-created directory. A leaf-only
  ; check would allow a junction in the middle of the path to redirect writes.
  StrCpy $5 "$1"
  StrCpy $6 16
  parents:
    StrLen $2 "$5"
    IntCmp $2 3 parentsDone parentsDone
    Call ${PREFIX}CheckPayloadEntry
    ${GetParent} "$5" $5
    Goto parents
  parentsDone:
  System::Call 'shlwapi::PathIsRootW(w r1) i.r2'
  ${If} $2 != 0
  ${OrIf} $1 == "$PROFILE"
  ${OrIf} $1 == "$DOCUMENTS"
  ${OrIf} $1 == "$DESKTOP"
  ${OrIf} $1 == "$APPDATA"
  ${OrIf} $1 == "$LOCALAPPDATA"
  ${OrIf} $1 == "$LOCALAPPDATA\Programs"
  ${OrIf} $1 == "$WINDIR"
  ${OrIf} $1 == "$SYSDIR"
  ${OrIf} $1 == "$PROGRAMFILES"
  ${OrIf} $1 == "$PROGRAMFILES64"
    Goto unsafe
  ${EndIf}
  StrLen $2 "$LOCALAPPDATA\Vela\"
  StrCpy $3 "$1\" $2
  StrCmp $3 "$LOCALAPPDATA\Vela\" unsafe
  System::Call 'kernel32::GetFileAttributesW(w r1) i.r2 ?e'
  Pop $3
  ${If} $2 == -1
    !if "${PREFIX}" == ""
      ; Only FILE_NOT_FOUND and PATH_NOT_FOUND allow a new directory.
      StrCmp $3 2 valid
      StrCmp $3 3 valid
    !endif
    Goto unsafe
  ${EndIf}
  IntOp $3 $2 & 0x410 ; DIRECTORY without REPARSE_POINT
  IntCmp $3 0x10 0 unsafe unsafe
  !if "${PREFIX}" == ""
    System::Call 'shlwapi::PathIsDirectoryEmptyW(w r1) i.r3'
    StrCmp $3 1 valid
    ; This marker can only be set after an earlier successful directory check.
    ReadRegStr $0 HKCU "${PENDING_KEY}" "$1"
    StrCmp $0 "installing" valid
  !endif
  ReadRegStr $0 HKCU "${UNINST_KEY}" "InstallLocation"
  StrCmp $0 "" unsafe
  GetFullPathName $0 "$0"
  StrCmp $0 $1 0 unsafe
  IfFileExists "$1\${APP_EXE}" valid
  IfFileExists "$1\uninstall.exe" valid
  unsafe:
    !insertmacro PrecheckFail "目录保护：请选择新的空目录，或使用已登记的 Vela 安装目录。"
  valid:
    StrCpy $INSTDIR "$1"
    !insertmacro VelaCheckPayload "${PREFIX}"
FunctionEnd
!macroend
!insertmacro TargetGuard ""
!insertmacro TargetGuard "un."

!macro VideoExtensions ACTION
  !insertmacro ${ACTION} ".mkv"
  !insertmacro ${ACTION} ".mp4"
  !insertmacro ${ACTION} ".webm"
  !insertmacro ${ACTION} ".avi"
  !insertmacro ${ACTION} ".mov"
  !insertmacro ${ACTION} ".flv"
  !insertmacro ${ACTION} ".m2ts"
  !insertmacro ${ACTION} ".ts"
!macroend

!macro RegisterVideoExtension EXT
  WriteRegStr HKCU "Software\Classes\${EXT}\OpenWithProgids" "${VIDEO_PROGID}" ""
  WriteRegStr HKCU "${CAPABILITIES}\FileAssociations" "${EXT}" "${VIDEO_PROGID}"
!macroend

!macro UnregisterVideoExtension EXT
  DeleteRegValue HKCU "Software\Classes\${EXT}\OpenWithProgids" "${VIDEO_PROGID}"
  DeleteRegKey /ifempty HKCU "Software\Classes\${EXT}\OpenWithProgids"
  DeleteRegKey /ifempty HKCU "Software\Classes\${EXT}"
!macroend

!macro RefreshFileAssociations
  ; SHCNE_ASSOCCHANGED / SHCNF_IDLIST: refresh the Shell association and icon caches.
  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)'
!macroend

Section "Vela" SecInstall
  SectionIn RO
  Call CheckUpdateTarget
  Call CheckOwnedDirectory
  StrCpy $UpdateFailure 22
  ClearErrors
  SetOutPath "$INSTDIR"
  ${If} ${Errors}
    !insertmacro PrecheckFail "安装失败：无法创建安装目录，请检查目录权限。"
  ${EndIf}
  WriteRegStr HKCU "${PENDING_KEY}" "$INSTDIR" "installing"
  ${If} ${Errors}
    !insertmacro PrecheckFail "安装失败：无法保存重试信息。"
  ${EndIf}
  ; Preserve legacy danmaku service settings once before replacing vela_runtime.json.
  System::Call 'kernel32::GetFileAttributesW(w "$INSTDIR\vela_runtime.json") i.r7'
  ${If} $7 != -1
    IntOp $7 $7 & 0x410
    ${If} $7 == 0
    ${AndIfNot} ${FileExists} "$LOCALAPPDATA\Vela\danmaku_services.json"
    ${AndIfNot} ${FileExists} "$LOCALAPPDATA\Vela\danmaku_services_legacy_runtime.json"
      CreateDirectory "$LOCALAPPDATA\Vela"
      CopyFiles /SILENT /FILESONLY "$INSTDIR\vela_runtime.json" "$LOCALAPPDATA\Vela\danmaku_services_legacy_runtime.json"
    ${EndIf}
  ${EndIf}
  ClearErrors
  File /r "${PAYLOAD_DIR}\*"
  ${If} ${Errors}
    !insertmacro PrecheckFail "安装失败：无法覆盖程序文件，请关闭 Vela 后重试。"
  ${EndIf}

  CreateDirectory "$SMPROGRAMS\Vela"
  CreateShortcut "$SMPROGRAMS\Vela\Vela.lnk" "$INSTDIR\${APP_EXE}"
  CreateShortcut "$DESKTOP\Vela.lnk" "$INSTDIR\${APP_EXE}"
  ${If} ${Errors}
    !insertmacro PrecheckFail "安装失败：无法创建开始菜单或桌面快捷方式。"
  ${EndIf}

  WriteUninstaller "$INSTDIR\uninstall.exe"
  ${If} ${Errors}
    !insertmacro PrecheckFail "安装失败：无法写入卸载器。"
  ${EndIf}

  WriteRegStr HKCU "${UNINST_KEY}" "DisplayName" "${APP_NAME}"
  WriteRegStr HKCU "${UNINST_KEY}" "DisplayVersion" "${APP_VERSION}"
  WriteRegStr HKCU "${UNINST_KEY}" "Publisher" "${APP_PUBLISHER}"
  WriteRegStr HKCU "${UNINST_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "${UNINST_KEY}" "DisplayIcon" "$INSTDIR\${APP_EXE},0"
  WriteRegStr HKCU "${UNINST_KEY}" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegDWORD HKCU "${UNINST_KEY}" "EstimatedSize" "${PAYLOAD_SIZE_KB}"
  WriteRegDWORD HKCU "${UNINST_KEY}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINST_KEY}" "NoRepair" 1
  ${If} ${Errors}
    !insertmacro PrecheckFail "安装失败：无法登记当前用户的卸载信息。"
  ${EndIf}
  DeleteRegValue HKCU "${PENDING_KEY}" "$INSTDIR"
  DeleteRegKey /ifempty HKCU "${PENDING_KEY}"
SectionEnd

Section /o "在「打开方式」和系统默认应用中显示 Vela" SecFileAssociations
  ClearErrors
  WriteRegStr HKCU "${VIDEO_CLASS}" "" "Vela 视频"
  WriteRegStr HKCU "${VIDEO_CLASS}\DefaultIcon" "" '"$INSTDIR\${APP_EXE}",0'
  WriteRegStr HKCU "${VIDEO_CLASS}\shell\open\command" "" '"$INSTDIR\${APP_EXE}" "%1"'
  WriteRegStr HKCU "${CAPABILITIES}" "ApplicationName" "${APP_NAME}"
  WriteRegStr HKCU "${CAPABILITIES}" "ApplicationDescription" "Vela 看番播放器"
  !insertmacro VideoExtensions RegisterVideoExtension
  WriteRegStr HKCU "Software\RegisteredApplications" "${APP_NAME}" "${CAPABILITIES}"
  ${If} ${Errors}
    !insertmacro PrecheckFail "安装失败：无法登记当前用户的文件关联。"
  ${EndIf}
  !insertmacro RefreshFileAssociations
SectionEnd

Section "Uninstall"
  SetShellVarContext current
  Call un.CheckOwnedDirectory

  ; Keep the uninstaller and its registration until managed files are gone.
  ; Unknown files (including old sidecar history) are left in place.
  ClearErrors
  !insertmacro VelaDeletePayload
  ${If} ${Errors}
    !insertmacro PrecheckFail "卸载失败：程序文件仍在使用，请关闭 Vela 后重新卸载。"
  ${EndIf}
  !insertmacro VelaRemoveEmptyDirectories
  ClearErrors
  Delete "$DESKTOP\Vela.lnk"
  Delete "$SMPROGRAMS\Vela\Vela.lnk"
  ${If} ${Errors}
    !insertmacro PrecheckFail "卸载失败：无法移除快捷方式，请重试。"
  ${EndIf}
  RMDir "$SMPROGRAMS\Vela"

  ClearErrors
  Delete "$INSTDIR\uninstall.exe"
  ${If} ${Errors}
    !insertmacro PrecheckFail "卸载失败：无法移除卸载器，请重试。"
  ${EndIf}
  RMDir "$INSTDIR"
  DeleteRegKey HKCU "${UNINST_KEY}"
  DeleteRegValue HKCU "${PENDING_KEY}" "$INSTDIR"
  DeleteRegKey /ifempty HKCU "${PENDING_KEY}"
  DeleteRegValue HKCU "Software\RegisteredApplications" "${APP_NAME}"
  DeleteRegKey HKCU "${CAPABILITIES}"
  DeleteRegKey /ifempty HKCU "Software\Vela"
  !insertmacro VideoExtensions UnregisterVideoExtension
  DeleteRegKey HKCU "${VIDEO_CLASS}"
  !insertmacro RefreshFileAssociations

SectionEnd

!ifdef VELA_UI_DIR
  !include "vela_welcome.nsh"
!endif
