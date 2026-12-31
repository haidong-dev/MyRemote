//go:build windows

package main

import (
	"log"
	"sort"
	"sync"
	"syscall"
	"time"
	"unicode/utf16"
	"unsafe"
)

var (
	modUser32   = syscall.NewLazyDLL("user32.dll")
	modKernel32 = syscall.NewLazyDLL("kernel32.dll")
	modShell32  = syscall.NewLazyDLL("shell32.dll")

	procSetProcessDpiAwarenessContext = modUser32.NewProc("SetProcessDpiAwarenessContext")
	procSetProcessDPIAware            = modUser32.NewProc("SetProcessDPIAware")
	procGetSystemMetrics              = modUser32.NewProc("GetSystemMetrics")
	procEnumDisplayMonitors           = modUser32.NewProc("EnumDisplayMonitors")
	procGetMonitorInfoW               = modUser32.NewProc("GetMonitorInfoW")
	procSendInput                     = modUser32.NewProc("SendInput")
	procOpenClipboard                 = modUser32.NewProc("OpenClipboard")
	procCloseClipboard                = modUser32.NewProc("CloseClipboard")
	procEmptyClipboard                = modUser32.NewProc("EmptyClipboard")
	procGetClipboardData              = modUser32.NewProc("GetClipboardData")
	procSetClipboardData              = modUser32.NewProc("SetClipboardData")

	procGlobalAlloc  = modKernel32.NewProc("GlobalAlloc")
	procGlobalLock   = modKernel32.NewProc("GlobalLock")
	procGlobalUnlock = modKernel32.NewProc("GlobalUnlock")
	procGlobalFree   = modKernel32.NewProc("GlobalFree")

	procShellExecuteW = modShell32.NewProc("ShellExecuteW")
)

const (
	smXVirtualScreen  = 76
	smYVirtualScreen  = 77
	smCXVirtualScreen = 78
	smCYVirtualScreen = 79
	smCXScreen        = 0
	smCYScreen        = 1

	inputMouse    = 0
	inputKeyboard = 1

	mouseEventfMove        = 0x0001
	mouseEventfLeftDown    = 0x0002
	mouseEventfLeftUp      = 0x0004
	mouseEventfRightDown   = 0x0008
	mouseEventfRightUp     = 0x0010
	mouseEventfMiddleDown  = 0x0020
	mouseEventfMiddleUp    = 0x0040
	mouseEventfWheel       = 0x0800
	mouseEventfHWheel      = 0x01000
	mouseEventfVirtualDesk = 0x4000
	mouseEventfAbsolute    = 0x8000

	keyEventfExtendedKey = 0x0001
	keyEventfKeyUp       = 0x0002
	keyEventfUnicode     = 0x0004

	cfUnicodeText = 13
	gmemMoveable  = 0x0002

	monitorInfoPrimary = 0x00000001
)

type winRect struct {
	Left   int32
	Top    int32
	Right  int32
	Bottom int32
}

type monitorInfoExW struct {
	CbSize    uint32
	RcMonitor winRect
	RcWork    winRect
	DwFlags   uint32
	SzDevice  [32]uint16
}

// On 64-bit Windows, INPUT is 40 bytes: uint32 Type + 4 bytes pad + 32-byte union.
type mouseInput struct {
	Dx          int32
	Dy          int32
	MouseData   uint32
	DwFlags     uint32
	Time        uint32
	_           uint32
	DwExtraInfo uintptr
}

type keybdInput struct {
	WVk         uint16
	WScan       uint16
	DwFlags     uint32
	Time        uint32
	_           uint32
	DwExtraInfo uintptr
}

type winInputMouse struct {
	Type uint32
	_    uint32
	Mi   mouseInput
}

type winInputKeybd struct {
	Type uint32
	_    uint32
	Ki   keybdInput
	_    [8]byte // pad to match sizeof(INPUT) == 40 on amd64
}

var (
	monEnumMu   sync.Mutex
	monEnumList []DisplayInfo
)

func initPlatformDPI() {
	// DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 == (HANDLE)-4
	if procSetProcessDpiAwarenessContext.Find() == nil {
		neg4 := ^uintptr(3)
		_, _, _ = procSetProcessDpiAwarenessContext.Call(neg4)
		return
	}
	if procSetProcessDPIAware.Find() == nil {
		_, _, _ = procSetProcessDPIAware.Call()
	}
}

func openURLInBrowser(targetURL string) {
	verb, _ := syscall.UTF16PtrFromString("open")
	u, _ := syscall.UTF16PtrFromString(targetURL)
	_, _, _ = procShellExecuteW.Call(0, uintptr(unsafe.Pointer(verb)), uintptr(unsafe.Pointer(u)), 0, 0, 1)
}

func getVirtualDesktopBounds() VirtualDesktopBounds {
	l, _, _ := procGetSystemMetrics.Call(smXVirtualScreen)
	t, _, _ := procGetSystemMetrics.Call(smYVirtualScreen)
	w, _, _ := procGetSystemMetrics.Call(smCXVirtualScreen)
	h, _, _ := procGetSystemMetrics.Call(smCYVirtualScreen)
	if int(int32(w)) <= 0 || int(int32(h)) <= 0 {
		w, _, _ = procGetSystemMetrics.Call(smCXScreen)
		h, _, _ = procGetSystemMetrics.Call(smCYScreen)
		return VirtualDesktopBounds{Left: 0, Top: 0, Width: maxInt(1, int(int32(w))), Height: maxInt(1, int(int32(h)))}
	}
	return VirtualDesktopBounds{
		Left:   int(int32(l)),
		Top:    int(int32(t)),
		Width:  int(int32(w)),
		Height: int(int32(h)),
	}
}

var monitorEnumCallback = syscall.NewCallback(func(hMon uintptr, hdc uintptr, lprc uintptr, dwData uintptr) uintptr {
	var mi monitorInfoExW
	mi.CbSize = uint32(unsafe.Sizeof(mi))
	ret, _, _ := procGetMonitorInfoW.Call(hMon, uintptr(unsafe.Pointer(&mi)))
	if ret != 0 {
		w := int(mi.RcMonitor.Right - mi.RcMonitor.Left)
		h := int(mi.RcMonitor.Bottom - mi.RcMonitor.Top)
		if w > 0 && h > 0 {
			name := syscall.UTF16ToString(mi.SzDevice[:])
			monEnumList = append(monEnumList, DisplayInfo{
				ID:     uint32(hMon & 0xFFFFFFFF),
				Name:   name,
				Left:   int(mi.RcMonitor.Left),
				Top:    int(mi.RcMonitor.Top),
				Width:  w,
				Height: h,
				Main:   (mi.DwFlags & monitorInfoPrimary) != 0,
			})
		}
	}
	return 1
})

func enumerateDisplays(activeID uint32) []DisplayInfo {
	monEnumMu.Lock()
	monEnumList = nil
	_, _, _ = procEnumDisplayMonitors.Call(0, 0, monitorEnumCallback, 0)
	list := append([]DisplayInfo(nil), monEnumList...)
	monEnumMu.Unlock()

	if len(list) == 0 {
		vb := getVirtualDesktopBounds()
		list = []DisplayInfo{{
			Index:  1,
			ID:     1,
			Name:   "DISPLAY1",
			Left:   vb.Left,
			Top:    vb.Top,
			Width:  vb.Width,
			Height: vb.Height,
			Main:   true,
			Active: true,
		}}
		return list
	}

	sort.Slice(list, func(i, j int) bool {
		if list[i].Left != list[j].Left {
			return list[i].Left < list[j].Left
		}
		return list[i].Top < list[j].Top
	})

	matchedActive := false
	for i := range list {
		list[i].Index = i + 1
		if activeID != 0 && list[i].ID == activeID {
			list[i].Active = true
			matchedActive = true
		}
	}
	if !matchedActive {
		for i := range list {
			if list[i].Main {
				list[i].Active = true
				matchedActive = true
				break
			}
		}
		if !matchedActive && len(list) > 0 {
			list[0].Active = true
		}
	}
	return list
}

func sendMouseInput(in winInputMouse) {
	_, _, _ = procSendInput.Call(1, uintptr(unsafe.Pointer(&in)), unsafe.Sizeof(in))
}

func sendKeybdInput(in winInputKeybd) {
	_, _, _ = procSendInput.Call(1, uintptr(unsafe.Pointer(&in)), unsafe.Sizeof(in))
}

func injectMouseMove(nx, ny float64, mon DisplayInfo) {
	virt := getVirtualDesktopBounds()
	ax, ay := normalizedToAbsoluteWin32(nx, ny, mon, virt)
	sendMouseInput(winInputMouse{
		Type: inputMouse,
		Mi: mouseInput{
			Dx:      ax,
			Dy:      ay,
			DwFlags: mouseEventfMove | mouseEventfAbsolute | mouseEventfVirtualDesk,
		},
	})
}

func injectMouseButton(button int, down bool, nx, ny float64, mon DisplayInfo) {
	virt := getVirtualDesktopBounds()
	ax, ay := normalizedToAbsoluteWin32(nx, ny, mon, virt)
	var btnFlag uint32
	switch button {
	case 2:
		if down {
			btnFlag = mouseEventfRightDown
		} else {
			btnFlag = mouseEventfRightUp
		}
	case 1:
		if down {
			btnFlag = mouseEventfMiddleDown
		} else {
			btnFlag = mouseEventfMiddleUp
		}
	default:
		if down {
			btnFlag = mouseEventfLeftDown
		} else {
			btnFlag = mouseEventfLeftUp
		}
	}
	sendMouseInput(winInputMouse{
		Type: inputMouse,
		Mi: mouseInput{
			Dx:      ax,
			Dy:      ay,
			DwFlags: mouseEventfMove | mouseEventfAbsolute | mouseEventfVirtualDesk | btnFlag,
		},
	})
}

func injectMouseWheel(dx, dy int) {
	if dy != 0 {
		// Web/iOS sends pixel-like scroll deltas; scale smoothly to Win32 WHEEL_DELTA (120)
		delta := dy * 3
		if delta > 0 && delta < 30 {
			delta = 30
		} else if delta < 0 && delta > -30 {
			delta = -30
		}
		sendMouseInput(winInputMouse{
			Type: inputMouse,
			Mi: mouseInput{
				MouseData: uint32(int32(delta)),
				DwFlags:   mouseEventfWheel,
			},
		})
	}
	if dx != 0 {
		delta := -dx * 3
		if delta > 0 && delta < 30 {
			delta = 30
		} else if delta < 0 && delta > -30 {
			delta = -30
		}
		sendMouseInput(winInputMouse{
			Type: inputMouse,
			Mi: mouseInput{
				MouseData: uint32(int32(delta)),
				DwFlags:   mouseEventfHWheel,
			},
		})
	}
}

func isExtendedVK(vk uint16) bool {
	switch vk {
	case vkLeft, vkUp, vkRight, vkDown, vkHome, vkEnd, vkPrior, vkNext, vkInsert, vkDelete, vkRControl, vkRMenu, vkLWin, vkRWin:
		return true
	}
	return false
}

func sendVK(vk uint16, down bool) {
	var flags uint32
	if isExtendedVK(vk) {
		flags |= keyEventfExtendedKey
	}
	if !down {
		flags |= keyEventfKeyUp
	}
	sendKeybdInput(winInputKeybd{
		Type: inputKeyboard,
		Ki: keybdInput{
			WVk:     vk,
			DwFlags: flags,
		},
	})
}

func sendCombo(vks ...uint16) {
	for _, vk := range vks {
		sendVK(vk, true)
		time.Sleep(10 * time.Millisecond)
	}
	for i := len(vks) - 1; i >= 0; i-- {
		sendVK(vks[i], false)
		time.Sleep(10 * time.Millisecond)
	}
}

func injectKeyEvent(code string, down bool, meta, ctrl, alt, shift bool) {
	vk, ok := lookupWinVK(code)
	if !ok {
		return
	}
	// Translate Mac/iOS Cmd shortcuts (e.g. meta+C/V/X/Z/A/S/F/W/T/L/R) into native Windows Ctrl combos
	if meta && !ctrl && vk != vkLWin && vk != vkRWin {
		if down {
			sendVK(vkControl, true)
			sendVK(vk, true)
		} else {
			sendVK(vk, false)
			sendVK(vkControl, false)
		}
		return
	}
	_ = alt
	_ = shift
	sendVK(vk, down)
}

func injectUnicodeText(text string, backspaces int) {
	for i := 0; i < backspaces && i < 128; i++ {
		sendVK(vkBack, true)
		sendVK(vkBack, false)
		time.Sleep(4 * time.Millisecond)
	}
	if text == "" {
		return
	}
	units := utf16.Encode([]rune(text))
	for _, u := range units {
		sendKeybdInput(winInputKeybd{
			Type: inputKeyboard,
			Ki: keybdInput{
				WScan:   u,
				DwFlags: keyEventfUnicode,
			},
		})
		sendKeybdInput(winInputKeybd{
			Type: inputKeyboard,
			Ki: keybdInput{
				WScan:   u,
				DwFlags: keyEventfUnicode | keyEventfKeyUp,
			},
		})
	}
}

func injectQuickAction(action string) {
	switch action {
	case "desktop":
		sendCombo(vkLWin, 0x44) // Win + D
	case "mission_control", "app_expose":
		sendCombo(vkLWin, vkTab) // Win + Tab
	case "space_left":
		sendCombo(vkLControl, vkLWin, vkLeft)
	case "space_right":
		sendCombo(vkLControl, vkLWin, vkRight)
	case "esc":
		sendCombo(vkEscape)
	case "close_win":
		sendCombo(vkMenu, 0x73) // Alt + F4
	case "copy":
		sendCombo(vkControl, 0x43)
	case "paste":
		sendCombo(vkControl, 0x56)
	case "cut":
		sendCombo(vkControl, 0x58)
	case "undo":
		sendCombo(vkControl, 0x5A)
	case "select_all":
		sendCombo(vkControl, 0x41)
	case "volume_up":
		sendCombo(vkVolUp)
	case "volume_down":
		sendCombo(vkVolDown)
	case "volume_mute":
		sendCombo(vkVolMute)
	}
}

func releaseAllModifiers() {
	for _, vk := range []uint16{vkLShift, vkRShift, vkLControl, vkRControl, vkLMenu, vkRMenu, vkLWin, vkRWin, vkShift, vkControl, vkMenu} {
		sendVK(vk, false)
	}
}

func readSystemClipboard() string {
	ret, _, _ := procOpenClipboard.Call(0)
	if ret == 0 {
		return ""
	}
	defer procCloseClipboard.Call()

	hData, _, _ := procGetClipboardData.Call(cfUnicodeText)
	if hData == 0 {
		return ""
	}
	ptr, _, _ := procGlobalLock.Call(hData)
	if ptr == 0 {
		return ""
	}
	defer procGlobalUnlock.Call(hData)

	// Read null-terminated UTF-16LE string safely (capped at 64k code units)
	var u16 []uint16
	for i := 0; i < 65536; i++ {
		ch := *(*uint16)(unsafe.Pointer(ptr + uintptr(i)*2))
		if ch == 0 {
			break
		}
		u16 = append(u16, ch)
	}
	return string(utf16.Decode(u16))
}

func writeSystemClipboard(text string) {
	ret, _, _ := procOpenClipboard.Call(0)
	if ret == 0 {
		log.Printf("[clipboard] OpenClipboard failed")
		return
	}
	defer procCloseClipboard.Call()

	_, _, _ = procEmptyClipboard.Call()
	u16 := utf16.Encode([]rune(text))
	u16 = append(u16, 0)
	byteLen := uintptr(len(u16) * 2)

	hMem, _, _ := procGlobalAlloc.Call(gmemMoveable, byteLen)
	if hMem == 0 {
		return
	}
	ptr, _, _ := procGlobalLock.Call(hMem)
	if ptr == 0 {
		_, _, _ = procGlobalFree.Call(hMem)
		return
	}
	dst := unsafe.Slice((*uint16)(unsafe.Pointer(ptr)), len(u16))
	copy(dst, u16)
	_, _, _ = procGlobalUnlock.Call(hMem)

	res, _, _ := procSetClipboardData.Call(cfUnicodeText, hMem)
	if res == 0 {
		_, _, _ = procGlobalFree.Call(hMem)
	}
}
