//go:build !windows

package main

func initPlatformDPI() {}

func openURLInBrowser(targetURL string) {}

func getVirtualDesktopBounds() VirtualDesktopBounds {
	return VirtualDesktopBounds{Left: 0, Top: 0, Width: 1920, Height: 1080}
}

func enumerateDisplays(activeID uint32) []DisplayInfo {
	return []DisplayInfo{{
		Index:  1,
		ID:     1,
		Name:   "DISPLAY1",
		Left:   0,
		Top:    0,
		Width:  1920,
		Height: 1080,
		Main:   true,
		Active: true,
	}}
}

func injectMouseMove(nx, ny float64, mon DisplayInfo) {}

func injectMouseButton(button int, down bool, nx, ny float64, mon DisplayInfo) {}

func injectMouseWheel(dx, dy int) {}

func injectKeyEvent(code string, down bool, meta, ctrl, alt, shift bool) {}

func injectUnicodeText(text string, backspaces int) {}

func injectQuickAction(action string) {}

func releaseAllModifiers() {}

func readSystemClipboard() string { return "" }

func writeSystemClipboard(text string) {}
