; zigmol Windows installer (NSIS 3). Built on Linux or Windows:
;   makensis -DVERSION=0.5.0 -DEXE=path/to/zigmol.exe -DOUT=dist/zigmol-0.5.0-setup.exe packaging/windows/zigmol.nsi
; A per-user install: no administrator rights are needed. The files go to
; %LOCALAPPDATA%\Programs\zigmol, the shortcuts, file associations and the Apps & features
; entry are written for the current user only (HKCU). Settings live in %APPDATA%\zigmol.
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
!define CLASSES "Software\Classes"

Name "${APP} ${VERSION}"
OutFile "${OUT}"
InstallDir "$LOCALAPPDATA\Programs\${APP}"
InstallDirRegKey HKCU "Software\${APP}" "InstallDir"
RequestExecutionLevel user
SetCompressor /SOLID lzma

!define MUI_ICON "${ROOT}\assets\icons\zigmol.ico"
!define MUI_UNICON "${ROOT}\assets\icons\zigmol.ico"
!define MUI_ABORTWARNING
!define MUI_FINISHPAGE_RUN "$INSTDIR\zigmol.exe"
!define MUI_FINISHPAGE_RUN_TEXT "Start zigmol"

!insertmacro MUI_PAGE_LICENSE "${ROOT}\LICENSE.md"
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"
!insertmacro MUI_LANGUAGE "Japanese"

; one file type for this user: extension, ProgID, description
!macro Associate ext progid desc
  WriteRegStr HKCU "${CLASSES}\.${ext}" "" "${progid}"
  WriteRegStr HKCU "${CLASSES}\${progid}" "" "${desc}"
  WriteRegStr HKCU "${CLASSES}\${progid}\DefaultIcon" "" "$INSTDIR\zigmol.exe,0"
  WriteRegStr HKCU "${CLASSES}\${progid}\shell\open\command" "" '"$INSTDIR\zigmol.exe" "%1"'
!macroend
!macro Unassociate ext progid
  DeleteRegKey HKCU "${CLASSES}\${progid}"
  ReadRegStr $0 HKCU "${CLASSES}\.${ext}" ""
  StrCmp $0 "${progid}" 0 +2
    DeleteRegKey HKCU "${CLASSES}\.${ext}"
!macroend

Section "zigmol" SecMain
  SectionIn RO
  SetOutPath "$INSTDIR"
  File "/oname=zigmol.exe" "${EXE}"
  File "${ROOT}\LICENSE.md"
  File "${ROOT}\README.md"
  File "${ROOT}\README_jp.md"
  File "${ROOT}\THIRD_PARTY_NOTICES.md"
  WriteUninstaller "$INSTDIR\uninstall.exe"
  WriteRegStr HKCU "Software\${APP}" "InstallDir" "$INSTDIR"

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
  !insertmacro Associate "gro" "zigmol.gro" "GROMACS coordinates"
  !insertmacro Associate "zms" "zigmol.zms" "zigmol session"
  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)'

  ; Apps & features entry (for this user)
  WriteRegStr HKCU "${UNINST_KEY}" "DisplayName" "zigmol"
  WriteRegStr HKCU "${UNINST_KEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "${UNINST_KEY}" "Publisher" "iwahibari"
  WriteRegStr HKCU "${UNINST_KEY}" "URLInfoAbout" "https://github.com/iwahibari/zigmol"
  WriteRegStr HKCU "${UNINST_KEY}" "DisplayIcon" "$INSTDIR\zigmol.exe"
  WriteRegStr HKCU "${UNINST_KEY}" "UninstallString" '"$INSTDIR\uninstall.exe"'
  WriteRegStr HKCU "${UNINST_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegDWORD HKCU "${UNINST_KEY}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINST_KEY}" "NoRepair" 1
  ${GetSize} "$INSTDIR" "/S=0K" $0 $1 $2
  IntFmt $0 "0x%08X" $0
  WriteRegDWORD HKCU "${UNINST_KEY}" "EstimatedSize" "$0"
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
  !insertmacro Unassociate "gro" "zigmol.gro"
  !insertmacro Unassociate "zms" "zigmol.zms"
  System::Call 'shell32::SHChangeNotify(i 0x08000000, i 0, p 0, p 0)'
  DeleteRegKey HKCU "${UNINST_KEY}"
  DeleteRegKey HKCU "Software\${APP}"
  ; settings in %APPDATA%\zigmol are the user's and stay
SectionEnd
