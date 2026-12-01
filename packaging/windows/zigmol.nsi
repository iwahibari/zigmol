; zigmol Windows installer (NSIS 3). Built on Linux or Windows:
;   makensis -DVERSION=0.5.0 -DEXE=path/to/zigmol.exe -DOUT=dist/zigmol-0.5.0-setup.exe packaging/windows/zigmol.nsi
; Installs into Program Files, adds Start Menu and Desktop shortcuts, associates the
; structure / session file types, and registers an uninstaller in Apps & features.
Unicode true
!include "MUI2.nsh"
!include "FileFunc.nsh"

!ifndef VERSION
  !define VERSION "0.0.0"
!endif
!ifndef EXE
  !define EXE "zig-out\windows\bin\zigmol.exe"
!endif
!ifndef OUT
  !define OUT "zigmol-${VERSION}-setup.exe"
!endif
!define ROOT "..\.."
!define APP "zigmol"
!define UNINST_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\${APP}"

Name "${APP} ${VERSION}"
OutFile "${OUT}"
InstallDir "$PROGRAMFILES64\${APP}"
InstallDirRegKey HKLM "Software\${APP}" "InstallDir"
RequestExecutionLevel admin
SetCompressor /SOLID lzma

!define MUI_ICON "${ROOT}\assets\icons\zigmol.ico"
!define MUI_UNICON "${ROOT}\assets\icons\zigmol.ico"
!define MUI_ABORTWARNING
!define MUI_FINISHPAGE_RUN ""
!define MUI_FINISHPAGE_RUN_FUNCTION LaunchUnelevated
!define MUI_FINISHPAGE_RUN_TEXT "Start zigmol"

!insertmacro MUI_PAGE_LICENSE "${ROOT}\LICENSE.md"
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"
!insertmacro MUI_LANGUAGE "Japanese"

; one file type: extension, ProgID, description
!macro Associate ext progid desc
  WriteRegStr HKCR ".${ext}" "" "${progid}"
  WriteRegStr HKCR "${progid}" "" "${desc}"
  WriteRegStr HKCR "${progid}\DefaultIcon" "" "$INSTDIR\zigmol.exe,0"
  WriteRegStr HKCR "${progid}\shell\open\command" "" '"$INSTDIR\zigmol.exe" "%1"'
!macroend
!macro Unassociate ext progid
  DeleteRegKey HKCR "${progid}"
  ReadRegStr $0 HKCR ".${ext}" ""
  StrCmp $0 "${progid}" 0 +2
    DeleteRegKey HKCR ".${ext}"
!macroend

;; The installer runs elevated; a program started straight from it inherits that, and then
;; user-level tools (PowerToys key remaps, IME helpers, clipboard managers) cannot reach it.
;; Starting through explorer.exe gives zigmol the ordinary user token.
Function LaunchUnelevated
  Exec '"$WINDIR\explorer.exe" "$INSTDIR\zigmol.exe"'
FunctionEnd

Section "zigmol" SecMain
  SectionIn RO
  SetOutPath "$INSTDIR"
  File "/oname=zigmol.exe" "${EXE}"
  File "${ROOT}\LICENSE.md"
  File "${ROOT}\README.md"
  File "${ROOT}\README_jp.md"
  File "${ROOT}\THIRD_PARTY_NOTICES.md"
  WriteUninstaller "$INSTDIR\uninstall.exe"
  WriteRegStr HKLM "Software\${APP}" "InstallDir" "$INSTDIR"

  CreateDirectory "$SMPROGRAMS\${APP}"
  CreateShortcut "$SMPROGRAMS\${APP}\zigmol.lnk" "$INSTDIR\zigmol.exe"
  CreateShortcut "$SMPROGRAMS\${APP}\Uninstall zigmol.lnk" "$INSTDIR\uninstall.exe"
  CreateShortcut "$DESKTOP\zigmol.lnk" "$INSTDIR\zigmol.exe"

  !insertmacro Associate "pdb" "zigmol.pdb" "Protein Data Bank structure"
  !insertmacro Associate "ent" "zigmol.ent" "Protein Data Bank structure"
  !insertmacro Associate "cif" "zigmol.cif" "mmCIF structure"
  !insertmacro Associate "mmcif" "zigmol.mmcif" "mmCIF structure"
  !insertmacro Associate "sdf" "zigmol.sdf" "SDF molecule"
  !insertmacro Associate "mol2" "zigmol.mol2" "MOL2 molecule"
  !insertmacro Associate "zms" "zigmol.zms" "zigmol session"
  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)'

  ; Apps & features entry
  WriteRegStr HKLM "${UNINST_KEY}" "DisplayName" "zigmol"
  WriteRegStr HKLM "${UNINST_KEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKLM "${UNINST_KEY}" "Publisher" "iwahibari"
  WriteRegStr HKLM "${UNINST_KEY}" "URLInfoAbout" "https://github.com/iwahibari/zigmol"
  WriteRegStr HKLM "${UNINST_KEY}" "DisplayIcon" "$INSTDIR\zigmol.exe"
  WriteRegStr HKLM "${UNINST_KEY}" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegStr HKLM "${UNINST_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegDWORD HKLM "${UNINST_KEY}" "NoModify" 1
  WriteRegDWORD HKLM "${UNINST_KEY}" "NoRepair" 1
  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  IntFmt $0 "0x%08X" $0
  WriteRegDWORD HKLM "${UNINST_KEY}" "EstimatedSize" "$0"
SectionEnd

Section "Uninstall"
  Delete "$INSTDIR\zigmol.exe"
  Delete "$INSTDIR\LICENSE.md"
  Delete "$INSTDIR\README.md"
  Delete "$INSTDIR\README_jp.md"
  Delete "$INSTDIR\THIRD_PARTY_NOTICES.md"
  Delete "$INSTDIR\uninstall.exe"
  RMDir "$INSTDIR"
  Delete "$SMPROGRAMS\${APP}\zigmol.lnk"
  Delete "$SMPROGRAMS\${APP}\Uninstall zigmol.lnk"
  RMDir "$SMPROGRAMS\${APP}"
  Delete "$DESKTOP\zigmol.lnk"
  !insertmacro Unassociate "pdb" "zigmol.pdb"
  !insertmacro Unassociate "ent" "zigmol.ent"
  !insertmacro Unassociate "cif" "zigmol.cif"
  !insertmacro Unassociate "mmcif" "zigmol.mmcif"
  !insertmacro Unassociate "sdf" "zigmol.sdf"
  !insertmacro Unassociate "mol2" "zigmol.mol2"
  !insertmacro Unassociate "zms" "zigmol.zms"
  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)'
  DeleteRegKey HKLM "${UNINST_KEY}"
  DeleteRegKey HKLM "Software\${APP}"
  ; settings in %APPDATA%\zigmol are the user's and stay
SectionEnd
