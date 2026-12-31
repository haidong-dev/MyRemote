package main

import "math"

// DisplayInfo describes a physical Windows monitor in virtual-desktop coordinates.
type DisplayInfo struct {
	Index  int    `json:"index"`
	ID     uint32 `json:"id"`
	Name   string `json:"name"`
	Left   int    `json:"left"`
	Top    int    `json:"top"`
	Width  int    `json:"width"`
	Height int    `json:"height"`
	Main   bool   `json:"main"`
	Active bool   `json:"active"`
}

// VirtualDesktopBounds represents the combined bounding box across all monitors (SM_XVIRTUALSCREEN..).
type VirtualDesktopBounds struct {
	Left   int
	Top    int
	Width  int
	Height int
}

// normalizedToAbsoluteWin32 converts normalized monitor coordinates (0..1, 0..1) into
// Windows SendInput MOUSEEVENTF_ABSOLUTE|MOUSEEVENTF_VIRTUALDESK coordinates (0..65535).
func normalizedToAbsoluteWin32(nx, ny float64, mon DisplayInfo, virt VirtualDesktopBounds) (int32, int32) {
	if nx < 0 {
		nx = 0
	} else if nx > 1 {
		nx = 1
	}
	if ny < 0 {
		ny = 0
	} else if ny > 1 {
		ny = 1
	}
	px := float64(mon.Left) + nx*float64(maxInt(1, mon.Width-1))
	py := float64(mon.Top) + ny*float64(maxInt(1, mon.Height-1))

	vw := float64(maxInt(1, virt.Width-1))
	vh := float64(maxInt(1, virt.Height-1))

	ax := int32(math.Round(((px - float64(virt.Left)) * 65535.0) / vw))
	ay := int32(math.Round(((py - float64(virt.Top)) * 65535.0) / vh))
	if ax < 0 {
		ax = 0
	} else if ax > 65535 {
		ax = 65535
	}
	if ay < 0 {
		ay = 0
	} else if ay > 65535 {
		ay = 65535
	}
	return ax, ay
}

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}

// Common Windows Virtual-Key codes (VK_*)
const (
	vkBack      uint16 = 0x08
	vkTab       uint16 = 0x09
	vkReturn    uint16 = 0x0D
	vkShift     uint16 = 0x10
	vkControl   uint16 = 0x11
	vkMenu      uint16 = 0x12 // Alt
	vkCapital   uint16 = 0x14
	vkEscape    uint16 = 0x1B
	vkSpace     uint16 = 0x20
	vkPrior     uint16 = 0x21 // PageUp
	vkNext      uint16 = 0x22 // PageDown
	vkEnd       uint16 = 0x23
	vkHome      uint16 = 0x24
	vkLeft      uint16 = 0x25
	vkUp        uint16 = 0x26
	vkRight     uint16 = 0x27
	vkDown      uint16 = 0x28
	vkInsert    uint16 = 0x2D
	vkDelete    uint16 = 0x2E
	vkLWin      uint16 = 0x5B
	vkRWin      uint16 = 0x5C
	vkLShift    uint16 = 0xA0
	vkRShift    uint16 = 0xA1
	vkLControl  uint16 = 0xA2
	vkRControl  uint16 = 0xA3
	vkLMenu     uint16 = 0xA4
	vkRMenu     uint16 = 0xA5
	vkVolMute   uint16 = 0xAD
	vkVolDown   uint16 = 0xAE
	vkVolUp     uint16 = 0xAF
	vkOem1      uint16 = 0xBA // ;:
	vkOemPlus   uint16 = 0xBB // =+
	vkOemComma  uint16 = 0xBC // ,<
	vkOemMinus  uint16 = 0xBD // -_
	vkOemPeriod uint16 = 0xBE // .>
	vkOem2      uint16 = 0xBF // /?
	vkOem3      uint16 = 0xC0 // `~
	vkOem4      uint16 = 0xDB // [{
	vkOem5      uint16 = 0xDC // \|
	vkOem6      uint16 = 0xDD // ]}
	vkOem7      uint16 = 0xDE // '"
)

// jsCodeToWinVK maps standard DOM KeyboardEvent.code (sent by Web, iOS, and macOS clients)
// to native Windows Virtual-Key codes.
var jsCodeToWinVK = map[string]uint16{
	"KeyA": 0x41, "KeyB": 0x42, "KeyC": 0x43, "KeyD": 0x44, "KeyE": 0x45,
	"KeyF": 0x46, "KeyG": 0x47, "KeyH": 0x48, "KeyI": 0x49, "KeyJ": 0x4A,
	"KeyK": 0x4B, "KeyL": 0x4C, "KeyM": 0x4D, "KeyN": 0x4E, "KeyO": 0x4F,
	"KeyP": 0x50, "KeyQ": 0x51, "KeyR": 0x52, "KeyS": 0x53, "KeyT": 0x54,
	"KeyU": 0x55, "KeyV": 0x56, "KeyW": 0x57, "KeyX": 0x58, "KeyY": 0x59, "KeyZ": 0x5A,
	"Digit0": 0x30, "Digit1": 0x31, "Digit2": 0x32, "Digit3": 0x33, "Digit4": 0x34,
	"Digit5": 0x35, "Digit6": 0x36, "Digit7": 0x37, "Digit8": 0x38, "Digit9": 0x39,
	"F1": 0x70, "F2": 0x71, "F3": 0x72, "F4": 0x73, "F5": 0x74, "F6": 0x75,
	"F7": 0x76, "F8": 0x77, "F9": 0x78, "F10": 0x79, "F11": 0x7A, "F12": 0x7B,
	"Enter": vkReturn, "NumpadEnter": vkReturn,
	"Escape": vkEscape, "Backspace": vkBack, "Tab": vkTab, "Space": vkSpace,
	"Delete": vkDelete, "Insert": vkInsert,
	"Home": vkHome, "End": vkEnd, "PageUp": vkPrior, "PageDown": vkNext,
	"ArrowLeft": vkLeft, "ArrowUp": vkUp, "ArrowRight": vkRight, "ArrowDown": vkDown,
	"CapsLock": vkCapital,
	"ShiftLeft": vkLShift, "ShiftRight": vkRShift,
	"ControlLeft": vkLControl, "ControlRight": vkRControl,
	"AltLeft": vkLMenu, "AltRight": vkRMenu,
	"MetaLeft": vkLWin, "MetaRight": vkRWin,
	"Minus": vkOemMinus, "Equal": vkOemPlus,
	"BracketLeft": vkOem4, "BracketRight": vkOem6, "Backslash": vkOem5,
	"Semicolon": vkOem1, "Quote": vkOem7, "Backquote": vkOem3,
	"Comma": vkOemComma, "Period": vkOemPeriod, "Slash": vkOem2,
	"Numpad0": 0x60, "Numpad1": 0x61, "Numpad2": 0x62, "Numpad3": 0x63, "Numpad4": 0x64,
	"Numpad5": 0x65, "Numpad6": 0x66, "Numpad7": 0x67, "Numpad8": 0x68, "Numpad9": 0x69,
	"NumpadMultiply": 0x6A, "NumpadAdd": 0x6B, "NumpadSubtract": 0x6D,
	"NumpadDecimal": 0x6E, "NumpadDivide": 0x6F,
}

func lookupWinVK(code string) (uint16, bool) {
	vk, ok := jsCodeToWinVK[code]
	return vk, ok
}
