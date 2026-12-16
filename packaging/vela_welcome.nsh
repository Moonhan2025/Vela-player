; UI-only adapter. The originals remain available in high contrast mode or if
; the native view cannot start. Silent installs never visit these page hooks.
; VelaWelcome uses NSIS Unicode registers $R0..$R3, never the payload directory.
Function VelaShowWelcome
  InitPluginsDir
  File "/oname=$PLUGINSDIR\vela-lake.jpg" "vela-lake.jpg"
  File "/oname=$PLUGINSDIR\vela-logo.png" "vela-logo.png"
  File "/oname=$PLUGINSDIR\Vela-License.txt" "..\LICENSE"
  StrCpy $R0 "$PLUGINSDIR"
  StrCpy $R1 "${APP_VERSION}"
  StrCpy $R2 "$INSTDIR"
  StrCpy $R3 "$UpdateTarget"
  VelaWelcome::Attach /NOUNLOAD
  StrCpy $VelaUI $R0
FunctionEnd

Function VelaWelcomeOptions
  ${If} $VelaUI == "ready"
    VelaWelcome::Options /NOUNLOAD
    ; A lost render device can return control to the native welcome page.
    ; Keep its original directory and let MUI show the remaining options.
    ${If} $R0 == ""
      StrCpy $VelaUI ""
      Return
    ${EndIf}
    ${If} $UpdateTarget == ""
      StrCpy $INSTDIR "$R0"
    ${EndIf}
    SectionSetFlags ${SecFileAssociations} $R1
  ${EndIf}
FunctionEnd

Function SkipVelaComponents
  ${If} $VelaUI == "ready"
    Abort
  ${EndIf}
FunctionEnd

Function VelaShowProgress
  ${If} $VelaUI == "ready"
    StrCpy $R0 "$mui.InstFilesPage.ProgressBar"
    VelaWelcome::Progress /NOUNLOAD
    StrCpy $VelaUI $R0
  ${EndIf}
FunctionEnd

Function VelaLeaveProgress
  ${If} $VelaUI == "ready"
    IfAbort 0 done
    VelaWelcome::Detach /NOUNLOAD
    StrCpy $VelaUI ""
  ${EndIf}
  done:
FunctionEnd

Function VelaShowFinish
  ${If} $VelaUI == "ready"
    StrCpy $R0 "$mui.FinishPage.Run"
    StrCpy $R1 "$mui.FinishPage"
    VelaWelcome::Finish /NOUNLOAD
    StrCpy $VelaUI $R0
  ${EndIf}
FunctionEnd

Function .onGUIEnd
  ${If} $VelaUI == "ready"
    VelaWelcome::Detach /NOUNLOAD
  ${EndIf}
FunctionEnd
