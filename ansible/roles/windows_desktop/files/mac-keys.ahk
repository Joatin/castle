; Managed by Ansible (castle, roles/windows_desktop). AutoHotkey v2.
; The Mac's shortcuts on Windows, for a keyboard that is used on both: the key
; that is Cmd on the Mac is the Windows key here, and Option is left Alt.
; Ctrl stays Ctrl, so Ctrl+C still interrupts in a terminal.
;
; Left alone: the game in front (Games, or anything borderless that covers the
; whole screen), programs running as administrator (Windows does not let this
; reach them), and Win+L, which Windows keeps for locking the screen.
#Requires AutoHotkey v2.0
#SingleInstance Force
#NoTrayIcon
SendMode "Input"
A_MaxHotkeysPerInterval := 300

Games := ["java.exe", "javaw.exe", "Minecraft.Windows.exe"]
Terminals := ["WindowsTerminal.exe"]

InFront(list) {
    for exe in list
        if WinActive("ahk_exe " exe)
            return true
    return false
}
; A window without a title bar that covers its whole screen.
Covers() {
    try {
        id := WinGetID("A")
        if WinGetClass(id) ~= "^(Progman|WorkerW|Shell_TrayWnd)$" || (WinGetStyle(id) & 0xC00000) = 0xC00000
            return false
        WinGetPos(&x, &y, &w, &h, id)
        Loop MonitorGetCount() {
            MonitorGet(A_Index, &l, &t, &r, &b)
            if (x <= l && y <= t && x + w >= r && y + h >= b)
                return true
        }
    }
    return false
}
Mac(*) => !InFront(Games) && !Covers()
Terminal(*) => InFront(Terminals) && Mac()
; The layout of the window in front: Swedish, where Option writes the brackets.
Swedish(*) {
    try {
        thread := DllCall("GetWindowThreadProcessId", "Ptr", WinGetID("A"), "Ptr", 0, "UInt")
        return (DllCall("GetKeyboardLayout", "UInt", thread, "Ptr") & 0xFFFF) = 0x041D && Mac()
    }
    return false
}
Map2(from, to) => Hotkey(from, (*) => Send(to))

; In a terminal first: of two with the same keys, the earlier one that fits wins.
HotIf Terminal
for key in StrSplit("cvtnwf")
    Map2("<#" key, "^+" key)

HotIf Swedish
for from, to in Map("7", "|", "8", "[", "9", "]", "2", "@", "+7", "\", "+8", "{", "+9", "}")
    Hotkey("<!" from, ((text, *) => SendText(text)).Bind(to))

HotIf Mac
; Cmd+letter is Ctrl+letter: copy, paste, cut, undo, all, save, find, tabs...
for key in StrSplit("abcdefgijknoprstuvwxyz1234567890,.-/")
    Map2("<#" key, "^" key)
for key in StrSplit("abcdefgijknoprstuvwxy")
    Map2("<#+" key, "^+" key)
Map2("<#+z", "^y")                  ; redo
Map2("<#=", "^{=}")                 ; zoom in
Map2("<#Enter", "^{Enter}")
Map2("<#q", "!{F4}")                ; quit
Map2("<#m", "#{Down}")              ; out of the way
Map2("<#h", "#{Down}")
Map2("<#Space", "#s")               ; Spotlight is Windows' search
Map2("<#+3", "#{PrintScreen}")      ; the whole screen, to Pictures\Screenshots
Map2("<#+4", "#+s")                 ; a piece of it
; Moving in text; with Shift, selecting.
for shift in ["", "+"] {
    Map2("<#" shift "Left", shift "{Home}")
    Map2("<#" shift "Right", shift "{End}")
    Map2("<#" shift "Up", "^" shift "{Home}")
    Map2("<#" shift "Down", "^" shift "{End}")
    Map2("<!" shift "Left", "^" shift "{Left}")
    Map2("<!" shift "Right", "^" shift "{Right}")
}
Map2("<#Backspace", "+{Home}{Delete}")
Map2("<!Backspace", "^{Backspace}")
; Ctrl+Option+arrow puts the window to the side, in place of Win+arrow.
for side in ["Left", "Right", "Up", "Down"]
    Map2("^<!" side, "#{" side "}")
; Cmd+click
Hotkey("<#LButton", (*) => Send("^{Click}"))
; Cmd+Tab: holds Alt for as long as Cmd is held.
Hotkey("<#Tab", (*) => Switch_("{Tab}"))
Hotkey("<#+Tab", (*) => Switch_("+{Tab}"))
Switch_(tab) {
    static open := false
    if !open {
        open := true
        Send("{LAlt down}")
        SetTimer(Release, 20)
    }
    Send(tab)
    Release() {
        if GetKeyState("LWin", "P")
            return
        SetTimer(Release, 0)
        Send("{LAlt up}")
        open := false
    }
}
HotIf
