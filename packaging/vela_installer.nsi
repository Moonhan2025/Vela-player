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

!ifndef PAYLOAD_DIR
  !error "缺少 /DPAYLOAD_DIR=<staging 目录>"
!endif
!ifndef PAYLOAD_SIZE_KB
  !define PAYLOAD_SIZE_KB 0
!endif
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

Var UpdateTarget

Name "${APP_NAME}"
OutFile "${OUTPUT_FILE}"
InstallDir "$LOCALAPPDATA\Programs\${APP_NAME}"
InstallDirRegKey HKCU "${UNINST_KEY}" "InstallLocation"

ShowInstDetails show
ShowUninstDetails show

VIProductVersion "${APP_VERSION_QUAD}"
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

!insertmacro MUI_PAGE_WELCOME
!define MUI_PAGE_CUSTOMFUNCTION_PRE SkipUpdateDirectoryPage
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_COMPONENTS
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH

!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES

!insertmacro MUI_LANGUAGE "SimpChinese"

!macro PrecheckFail MESSAGE
  FileOpen $9 "$TEMP\vela_setup_precheck.log" a
  FileWriteUTF16LE /BOM $9 "${MESSAGE}$\r$\n"
  FileClose $9
  ${If} ${Silent}
    SetErrorLevel 2
    Quit
  ${Else}
    MessageBox MB_ICONSTOP "${MESSAGE}"
    SetErrorLevel 2
    Abort
  ${EndIf}
!macroend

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
  ReadEnvStr $UpdateTarget "VELA_UPDATE_TARGET"
  ${If} $UpdateTarget != ""
    System::Call 'kernel32::SetEnvironmentVariableW(w "VELA_UPDATE_TARGET", p 0)'
    StrCpy $INSTDIR $UpdateTarget
    Call CheckUpdateTarget
  ${EndIf}
FunctionEnd

Function SkipUpdateDirectoryPage
  ${If} $UpdateTarget != ""
    Abort
  ${EndIf}
FunctionEnd

Function CheckUpdateTarget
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
    !insertmacro PrecheckFail "预检失败：请先关闭正在运行的 Vela，再继续安装。"
  ${EndIf}
FunctionEnd

Function .onInstFailed
  SetErrorLevel 2
FunctionEnd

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
  ClearErrors
  SetOutPath "$INSTDIR"
  File /r "${PAYLOAD_DIR}\*"
  ${If} ${Errors}
    !insertmacro PrecheckFail "安装失败：无法覆盖程序文件，请关闭 Vela 后重试。"
  ${EndIf}

  CreateDirectory "$SMPROGRAMS\Vela"
  CreateShortcut "$SMPROGRAMS\Vela\Vela.lnk" "$INSTDIR\${APP_EXE}"
  CreateShortcut "$DESKTOP\Vela.lnk" "$INSTDIR\${APP_EXE}"

  WriteUninstaller "$INSTDIR\uninstall.exe"

  WriteRegStr HKCU "${UNINST_KEY}" "DisplayName" "${APP_NAME}"
  WriteRegStr HKCU "${UNINST_KEY}" "DisplayVersion" "${APP_VERSION}"
  WriteRegStr HKCU "${UNINST_KEY}" "Publisher" "${APP_PUBLISHER}"
  WriteRegStr HKCU "${UNINST_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "${UNINST_KEY}" "DisplayIcon" "$INSTDIR\${APP_EXE},0"
  WriteRegStr HKCU "${UNINST_KEY}" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegDWORD HKCU "${UNINST_KEY}" "EstimatedSize" "${PAYLOAD_SIZE_KB}"
  WriteRegDWORD HKCU "${UNINST_KEY}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINST_KEY}" "NoRepair" 1
SectionEnd

Section /o "在「打开方式」和系统默认应用中显示 Vela" SecFileAssociations
  WriteRegStr HKCU "${VIDEO_CLASS}" "" "Vela 视频"
  WriteRegStr HKCU "${VIDEO_CLASS}\DefaultIcon" "" '"$INSTDIR\${APP_EXE}",0'
  WriteRegStr HKCU "${VIDEO_CLASS}\shell\open\command" "" '"$INSTDIR\${APP_EXE}" "%1"'
  WriteRegStr HKCU "${CAPABILITIES}" "ApplicationName" "${APP_NAME}"
  WriteRegStr HKCU "${CAPABILITIES}" "ApplicationDescription" "Vela 看番播放器"
  !insertmacro VideoExtensions RegisterVideoExtension
  WriteRegStr HKCU "Software\RegisteredApplications" "${APP_NAME}" "${CAPABILITIES}"
  !insertmacro RefreshFileAssociations
SectionEnd

Section "Uninstall"
  SetShellVarContext current

  Delete "$DESKTOP\Vela.lnk"
  RMDir /r "$SMPROGRAMS\Vela"

  DeleteRegKey HKCU "${UNINST_KEY}"
  DeleteRegValue HKCU "Software\RegisteredApplications" "${APP_NAME}"
  DeleteRegKey HKCU "${CAPABILITIES}"
  DeleteRegKey /ifempty HKCU "Software\Vela"
  !insertmacro VideoExtensions UnregisterVideoExtension
  DeleteRegKey HKCU "${VIDEO_CLASS}"
  !insertmacro RefreshFileAssociations

  RMDir /r "$INSTDIR"
SectionEnd
