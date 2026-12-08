#Requires AutoHotkey v2.0
#SingleInstance Force

; 画面を暗転する（ロックしない疑似消灯）
;
;   Win + Backspace   全モニターを暗転。キーかマウスを操作すると元に戻る
;   Win + Delete      暗転するモニターを選ぶ（選んだモニターだけを黒くする。他のモニターでは作業できる）
;
; モダンスタンバイ機（Surface など）では SC_MONITORPOWER で本当にディスプレイを消すと
; スリープと同じ扱いになり、サインイン設定によってはロックされる。
; そこで本当には消灯せず、黒いウィンドウを出して内蔵ディスプレイの明るさを 0 にする。
;
; 個別暗転の選択画面の操作:
;   ←↑↓→     選択するモニターを移動
;   Space      選択中のモニターに印を付ける / 外す（複数選択）
;   Enter      印を付けたモニター（なければ選択中のモニター）を暗転。暗転中なら解除
;   Delete     すべての個別暗転を解除
;   Esc        何もせずに閉じる（Win + Delete をもう一度押しても閉じる）
;
; 選択画面の表示中はフォーカスとキー・マウスの入力をすべて奪う（裏のアプリには何も届かない）。
; 個別に暗転した画面を左クリックすると、そのモニターだけ解除する。
; 個別暗転は積み重なる。モニター 1 を暗転中にもう一度選択画面から 2 を選ぶと、1 と 2 が両方黒くなる。
; 個別暗転中に全体暗転して戻ると、個別に暗転していたモニターは黒いまま残る。

LINK_PATH := A_Startup "\DisplayOff.lnk"

; 黒いウィンドウのタイトルと、暗転状態が変わったことを知らせるメッセージ。
; StorageBar.ahk のように自分で最前面に戻り続けるウィンドウは、これを見て暗転中は隠れる
; （NA で出す個別暗転ではフォーカスが動かないため、相手から見ると全画面アプリと区別できない）
BLANK_TITLE := "DisplayOff Blank"
BLANK_MSG := DllCall("RegisterWindowMessage", "Str", "DisplayOff.BlankChanged", "UInt")

; トレイアイコン: 月マーク付きモニター（ディスプレイのスリープ）
try TraySetIcon("imageres.dll", 97)
BuildMenu()

; フックを入れると A_TimeIdlePhysical が物理的な入力だけを数えるようになる
InstallKeybdHook()
InstallMouseHook()
CoordMode("Mouse", "Screen")

; ----- 全体暗転 -----
global blanked := false        ; 全体暗転中か
global allGui := ""            ; 全モニターを覆う黒いウィンドウ
global allPrevWin := 0         ; 全体暗転前のアクティブウィンドウ
global lastIdle := 0           ; 前回チェック時の A_TimeIdlePhysical

; ----- 個別暗転 -----
global blackGuis := Map()      ; モニター番号 -> 黒い Gui（個別に暗転中のモニターだけ）
global panels := Map()         ; モニター番号 -> 選択画面のウィンドウ {dim, gui, mark}
global marked := Map()         ; Space で印を付けたモニター番号
global selecting := false      ; 選択画面を表示中か
global selIndex := 1           ; 選択中のモニター番号
global pickerHook := ""        ; 選択画面のキー入力をすべて奪う InputHook
global pendingKey := ""        ; 押されて、離されるのを待っている確定キー
global pickerPrevWin := 0      ; 選択画面を出す前のアクティブウィンドウ
global brightnessMon := 0      ; 個別暗転で明るさを 0 にしたモニター番号（なければ 0）

; ----- 明るさ（全体暗転と個別暗転で共有） -----
global brightnessHolders := Map()   ; 明るさを 0 にしている側（"all" / "mon"）
global origBrightness := ""         ; 暗転前の明るさ

; モニター構成が変わったら番号や範囲がずれるので、すべて解除する
OnMessage(0x7E, OnDisplayChange)   ; WM_DISPLAYCHANGE
; 個別に暗転した画面をクリックしたら、そのモニターだけ解除する
OnMessage(0x202, OnBlackClick)     ; WM_LBUTTONUP
OnExit((*) => (ClosePicker(), UnblankAll(), Restore()))

; 選択画面の表示中は InputHook がキーを処理し、全体暗転中はどの入力でも復帰するので、
; どちらの間もホットキーは無効にしておく
#HotIf !selecting && !blanked
#Backspace:: {
    ; キーを離すまで待機して、離したときの入力ですぐ復帰しないようにする
    KeyWait("Backspace")
    KeyWait("LWin")
    KeyWait("RWin")
    Sleep(200)
    BlankAll()
}

#Delete:: {
    ; キーを離すまで待つ。選択画面はキーの押下も解放もすべて握りつぶすので、
    ; 押したままのキーがあると「押されたまま」の状態が残ってしまう
    KeyWait("Delete")
    KeyWait("LWin")
    KeyWait("RWin")
    ShowPicker()
}
#HotIf

; ===== 明るさ =====
; 最初に 0 にする側が元の明るさを保存し、最後に解除する側が元に戻す
DimBrightness(who) {
    global origBrightness
    if brightnessHolders.Has(who)
        return true
    if !brightnessHolders.Count {
        b := GetBrightness()
        if b = ""
            return false
        origBrightness := b
        SetBrightness(0)
    }
    brightnessHolders[who] := true
    return true
}

RestoreBrightness(who) {
    global origBrightness
    if !brightnessHolders.Has(who)
        return
    brightnessHolders.Delete(who)
    if !brightnessHolders.Count {
        SetBrightness(origBrightness)
        origBrightness := ""
    }
}

; ===== 全体暗転 =====
BlankAll() {
    global blanked, allGui, allPrevWin, lastIdle
    if blanked || selecting
        return
    blanked := true
    allPrevWin := WinExist("A")

    ; 内蔵ディスプレイの明るさを 0 にする（非対応でも黒画面は出す）
    DimBrightness("all")

    ; 仮想スクリーン全体（全モニター）を覆う黒いウィンドウ
    x := SysGet(76), y := SysGet(77), w := SysGet(78), h := SysGet(79)
    allGui := Gui("+AlwaysOnTop -Caption +ToolWindow", BLANK_TITLE)
    allGui.BackColor := "000000"
    ; アクティブにして表示し、復帰時に押したキーが裏のアプリに入らないようにする
    allGui.Show("x" x " y" y " w" w " h" h)
    DllCall("ShowCursor", "Int", false)
    NotifyBlankChanged()

    lastIdle := A_TimeIdlePhysical
    SetTimer(CheckInput, 100)
}

; 物理的な入力があったら（アイドル時間が前回より短くなったら）復帰する
CheckInput() {
    global lastIdle
    idle := A_TimeIdlePhysical
    if idle < lastIdle
        Restore()
    else
        lastIdle := idle
}

Restore() {
    global blanked, allGui
    if !blanked
        return
    SetTimer(CheckInput, 0)

    RestoreBrightness("all")
    DllCall("ShowCursor", "Int", true)
    try allGui.Destroy()
    allGui := ""
    NotifyBlankChanged()

    if allPrevWin && WinExist(allPrevWin)
        try WinActivate(allPrevWin)
    blanked := false
}

; ===== 個別暗転の選択画面 =====
ShowPicker() {
    global selecting, selIndex, pickerHook, pendingKey, pickerPrevWin
    if selecting || blanked
        return
    pickerPrevWin := WinExist("A")
    selIndex := MonitorFromMouse()
    marked.Clear()
    pendingKey := ""
    loop MonitorGetCount()
        panels[A_Index] := CreatePanel(A_Index)
    selecting := true
    UpdatePanels()
    ; フォーカスを奪う
    try WinActivate(panels[selIndex].gui)

    ; キー入力をすべて奪う。修飾キーだけは通す
    ; （選択画面の前から押していた Shift などの解放を握りつぶすと、押されたままになるため）
    ih := InputHook("")
    ih.VisibleText := false
    ih.VisibleNonText := false
    ih.KeyOpt("{All}", "N")
    ih.KeyOpt("{LShift}{RShift}{LCtrl}{RCtrl}{LAlt}{RAlt}", "V")
    ih.OnKeyDown := PickerKeyDown
    ih.OnKeyUp := PickerKeyUp
    ih.Start()
    pickerHook := ih
}

ClosePicker() {
    global selecting, pickerHook
    selecting := false
    if IsObject(pickerHook) {
        try pickerHook.Stop()
        pickerHook := ""
    }
    for , p in panels {
        try p.gui.Destroy()
        try p.dim.Destroy()
    }
    panels.Clear()
}

; 移動と印は押したときに、確定・取り消しは離したときに処理する
; （離す前に選択画面を閉じると、キーリピートや解放が裏のアプリに届くため）
PickerKeyDown(ih, vk, sc) {
    global pendingKey
    switch KeyNameOf(vk, sc) {
        case "Left", "NumpadLeft":   MoveSelection("left")
        case "Right", "NumpadRight": MoveSelection("right")
        case "Up", "NumpadUp":       MoveSelection("up")
        case "Down", "NumpadDown":   MoveSelection("down")
        case "Space":                ToggleMark()
        case "Enter", "NumpadEnter":
            if pendingKey = ""
                pendingKey := "apply"
        case "Delete", "NumpadDel":
            ; Win + Delete は「閉じる」として扱う
            if pendingKey = ""
                pendingKey := (GetKeyState("LWin", "P") || GetKeyState("RWin", "P")) ? "cancel" : "clear"
        case "Escape":
            if pendingKey = ""
                pendingKey := "cancel"
    }
}

PickerKeyUp(ih, vk, sc) {
    switch KeyNameOf(vk, sc) {
        case "Enter", "NumpadEnter":
            if pendingKey = "apply"
                FinishPicker("apply")
        case "Delete", "NumpadDel":
            if pendingKey = "clear" || pendingKey = "cancel"
                FinishPicker(pendingKey)
        case "Escape":
            if pendingKey = "cancel"
                FinishPicker("cancel")
    }
}

KeyNameOf(vk, sc) => GetKeyName(Format("vk{:X}sc{:X}", vk, sc))

; action: apply = 暗転 / 解除、clear = すべて解除、cancel = 何もしない
FinishPicker(action) {
    targets := []
    if action = "apply" {
        if marked.Count {
            for n in marked
                targets.Push(n)
        } else {
            targets.Push(selIndex)
        }
    }
    ClosePicker()

    if action = "apply" {
        for n in targets {
            if blackGuis.Has(n)
                Unblank(n)
            else
                Blank(n)
        }
    } else if action = "clear" {
        UnblankAll()
    }

    if pickerPrevWin && WinExist(pickerPrevWin)
        try WinActivate(pickerPrevWin)
}

; モニター n を覆う半透明の幕と、中央のパネル
CreatePanel(n) {
    MonitorGet(n, &L, &T, &R, &B)

    ; 幕: モニター全体を覆ってクリックやホイールを受け止める（裏のアプリに届かないように）
    dim := Gui("+AlwaysOnTop -Caption +ToolWindow -DPIScale +E0x08000000")   ; WS_EX_NOACTIVATE
    dim.BackColor := "000000"
    dim.Show("NA x" L " y" T " w" (R - L) " h" (B - T))
    WinSetTransparent(150, dim)
    WinMoveTop(dim)

    s := A_ScreenDPI / 96
    pw := Round(460 * s), ph := Round(300 * s)
    g := Gui("+AlwaysOnTop -Caption +ToolWindow -DPIScale")
    g.MarginX := 0, g.MarginY := 0
    g.SetFont("s72 bold cFFFFFF", "Segoe UI")
    g.AddText("x0 y" Round(16 * s) " w" pw " h" Round(120 * s) " Center BackgroundTrans", n)
    g.SetFont("s14 norm cFFFFFF", "Yu Gothic UI")
    g.AddText("x0 y" Round(136 * s) " w" pw " h" Round(34 * s) " Center BackgroundTrans"
        , blackGuis.Has(n) ? "暗転中" : "表示中")
    g.SetFont("s12 bold cFFD54F", "Yu Gothic UI")
    mark := g.AddText("x0 y" Round(172 * s) " w" pw " h" Round(30 * s) " Center BackgroundTrans", "")
    g.SetFont("s10 norm cDDDDDD", "Yu Gothic UI")
    g.AddText("x0 y" Round(214 * s) " w" pw " h" Round(70 * s) " Center BackgroundTrans"
        , "←↑↓→ 移動　Space 複数選択`nEnter 暗転 / 解除　Delete すべて解除`nEsc キャンセル")

    x := L + ((R - L) - pw) // 2
    y := T + ((B - T) - ph) // 2
    g.BackColor := "202020"
    g.Show("NA x" x " y" y " w" pw " h" ph)
    WinSetTransparent(240, g)
    WinMoveTop(g)
    return {dim: dim, gui: g, mark: mark}
}

; 選択中のパネルは青、印を付けたパネルは緑にする
UpdatePanels() {
    for n, p in panels {
        p.gui.BackColor := (n = selIndex) ? "0078D4" : marked.Has(n) ? "2E7D32" : "202020"
        p.mark.Text := marked.Has(n) ? "✔ 選択済み" : ""
        try WinRedraw(p.gui)
    }
}

ToggleMark() {
    if marked.Has(selIndex)
        marked.Delete(selIndex)
    else
        marked[selIndex] := true
    UpdatePanels()
}

; dir の方向で一番近いモニターに移る。その方向になければ番号順に巡回する
MoveSelection(dir) {
    global selIndex
    count := panels.Count
    if count <= 1
        return
    MonitorCenter(selIndex, &cx, &cy)
    best := 0, bestScore := 0
    loop count {
        n := A_Index
        if n = selIndex
            continue
        MonitorCenter(n, &x, &y)
        dx := x - cx, dy := y - cy
        switch dir {
            case "left":  main := -dx, side := Abs(dy)
            case "right": main := dx,  side := Abs(dy)
            case "up":    main := -dy, side := Abs(dx)
            case "down":  main := dy,  side := Abs(dx)
        }
        if main <= 0
            continue
        score := main + side * 2
        if !best || score < bestScore
            best := n, bestScore := score
    }
    if !best {
        step := (dir = "left" || dir = "up") ? -1 : 1
        best := Mod(selIndex - 1 + step + count, count) + 1
    }
    selIndex := best
    UpdatePanels()
    try WinActivate(panels[selIndex].gui)
}

; ===== 個別暗転 / 解除 =====
Blank(n) {
    global brightnessMon
    if blackGuis.Has(n) || n > MonitorGetCount()
        return
    MonitorGet(n, &L, &T, &R, &B)
    ; NA と WS_EX_NOACTIVATE で、他のモニターで使っているウィンドウのフォーカスを奪わない
    g := Gui("+AlwaysOnTop -Caption +ToolWindow -DPIScale +E0x08000000", BLANK_TITLE)
    g.BackColor := "000000"
    g.Show("NA x" L " y" T " w" (R - L) " h" (B - T))
    blackGuis[n] := g
    NotifyBlankChanged()

    ; 内蔵ディスプレイなら明るさも 0 にする
    if !brightnessMon && n = FindInternalMonitor() && DimBrightness("mon")
        brightnessMon := n
}

Unblank(n) {
    global brightnessMon
    if !blackGuis.Has(n)
        return
    if n = brightnessMon {
        RestoreBrightness("mon")
        brightnessMon := 0
    }
    try blackGuis[n].Destroy()
    blackGuis.Delete(n)
    NotifyBlankChanged()
}

; 暗転状態が変わったことを全トップレベルウィンドウに知らせる（HWND_BROADCAST）
NotifyBlankChanged() {
    DllCall("PostMessage", "Ptr", 0xFFFF, "UInt", BLANK_MSG, "Ptr", 0, "Ptr", 0)
}

UnblankAll(*) {
    nums := []
    for n in blackGuis
        nums.Push(n)
    for n in nums
        Unblank(n)
}

; ボタンを離したときに解除する。押したときに解除すると、離した入力が下のアプリに届くため
OnBlackClick(wParam, lParam, msg, hwnd) {
    for n, g in blackGuis {
        if g.Hwnd = hwnd {
            Unblank(n)
            return 0
        }
    }
}

OnDisplayChange(*) {
    ClosePicker()
    UnblankAll()
    Restore()
}

; ===== モニター =====
MonitorFromMouse() {
    MouseGetPos(&mx, &my)
    loop MonitorGetCount() {
        MonitorGet(A_Index, &L, &T, &R, &B)
        if mx >= L && mx < R && my >= T && my < B
            return A_Index
    }
    return MonitorGetPrimary()
}

MonitorCenter(n, &cx, &cy) {
    MonitorGet(n, &L, &T, &R, &B)
    cx := (L + R) / 2, cy := (T + B) / 2
}

; 内蔵ディスプレイ（WMI で明るさを変えられるモニター）の番号。見つからなければ 0
; EnumDisplayDevices の DeviceID  \\?\DISPLAY#SHP14C8#4&xxx#{guid}
; WMI の InstanceName            DISPLAY\SHP14C8\4&xxx_0
; を DISPLAY\SHP14C8\4&xxx の形にそろえて照合する
FindInternalMonitor() {
    wmiKeys := Map()
    try {
        wmi := ComObjGet("winmgmts:\\.\root\WMI")
        for m in wmi.ExecQuery("SELECT InstanceName FROM WmiMonitorBrightness WHERE Active=TRUE")
            wmiKeys[StrUpper(RegExReplace(m.InstanceName, "_\d+$"))] := true
    }
    if !wmiKeys.Count
        return 0
    loop MonitorGetCount() {
        n := A_Index
        for key in GetMonitorDeviceKeys(MonitorGetName(n))
            if wmiKeys.Has(key)
                return n
    }
    return 0
}

; アダプター名（\\.\DISPLAY1 など）につながっているモニターの DISPLAY\<ハードウェア ID>\<インスタンス>
GetMonitorDeviceKeys(adapterName) {
    keys := []
    dd := Buffer(840, 0)   ; DISPLAY_DEVICEW
    loop 16 {
        NumPut("UInt", dd.Size, dd, 0)
        ; EDD_GET_DEVICE_INTERFACE_NAME = 1
        if !DllCall("EnumDisplayDevicesW", "Str", adapterName, "UInt", A_Index - 1, "Ptr", dd, "UInt", 1)
            break
        if !(NumGet(dd, 324, "UInt") & 1)   ; StateFlags & DISPLAY_DEVICE_ACTIVE
            continue
        parts := StrSplit(StrGet(dd.Ptr + 328, 128, "UTF-16"), "#")   ; DeviceID
        if parts.Length >= 3
            keys.Push(StrUpper("DISPLAY\" parts[2] "\" parts[3]))
    }
    return keys
}

; ===== メニュー =====
BuildMenu() {
    m := A_TrayMenu
    m.Delete()
    m.Add("個別暗転をすべて解除", UnblankAll)
    m.Add()
    m.Add("スタートアップに登録", ToggleStartup)
    m.Add()
    m.Add("終了", (*) => ExitApp())
    m.Default := "個別暗転をすべて解除"
    A_IconTip := "DisplayOff`nWin + Backspace: 全画面を暗転`nWin + Delete: 暗転するディスプレイを選択"
    UpdateStartupCheck()
}

ToggleStartup(*) {
    if FileExist(LINK_PATH)
        FileDelete(LINK_PATH)
    else
        FileCreateShortcut(A_AhkPath, LINK_PATH, A_ScriptDir, '"' A_ScriptFullPath '"')
    UpdateStartupCheck()
}

UpdateStartupCheck() {
    if FileExist(LINK_PATH)
        A_TrayMenu.Check("スタートアップに登録")
    else
        A_TrayMenu.Uncheck("スタートアップに登録")
}

; 内蔵ディスプレイの明るさ（0-100）。取得できなければ空文字
GetBrightness() {
    try {
        wmi := ComObjGet("winmgmts:\\.\root\WMI")
        for m in wmi.ExecQuery("SELECT CurrentBrightness FROM WmiMonitorBrightness WHERE Active=TRUE")
            return m.CurrentBrightness
    }
    return ""
}

SetBrightness(level) {
    try {
        wmi := ComObjGet("winmgmts:\\.\root\WMI")
        for m in wmi.ExecQuery("SELECT * FROM WmiMonitorBrightnessMethods WHERE Active=TRUE")
            m.WmiSetBrightness(1, level)
    }
}
