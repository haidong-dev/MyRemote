package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/gorilla/websocket"
)

func TestAnnexBAssemblerCachesSPSPPSOnIDR(t *testing.T) {
	// Construct a stream: SPS (7) + PPS (8) + IDR (5) + P-frame (1) + second IDR (5, without SPS/PPS)
	var stream bytes.Buffer
	stream.Write([]byte{0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0xE0, 0x1F}) // SPS
	stream.Write([]byte{0x00, 0x00, 0x00, 0x01, 0x68, 0xCE, 0x3C, 0x80}) // PPS
	stream.Write([]byte{0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x01}) // IDR 1 (first_mb=0 -> MSB 1)
	stream.Write([]byte{0x00, 0x00, 0x01, 0x41, 0x9A, 0x22, 0x11})       // Non-IDR P-frame
	stream.Write([]byte{0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x99, 0x02}) // IDR 2 without inline SPS/PPS

	var frames []h264AccessUnit
	if err := streamAnnexB(&stream, func(au h264AccessUnit) {
		frames = append(frames, au)
	}); err != nil {
		t.Fatalf("streamAnnexB error: %v", err)
	}
	if len(frames) != 3 {
		t.Fatalf("expected 3 frames, got %d", len(frames))
	}
	if !frames[0].IsKeyframe || !bytes.Contains(frames[0].Data, []byte{0x67, 0x42, 0xE0, 0x1F}) {
		t.Fatalf("frame 0 should be keyframe with SPS prepended")
	}
	if frames[1].IsKeyframe {
		t.Fatalf("frame 1 should be non-keyframe")
	}
	if !frames[2].IsKeyframe || !bytes.Contains(frames[2].Data, []byte{0x67, 0x42, 0xE0, 0x1F}) || !bytes.Contains(frames[2].Data, []byte{0x68, 0xCE, 0x3C, 0x80}) {
		t.Fatalf("frame 2 should automatically prepend cached SPS+PPS before IDR")
	}
}

func TestMultiMonitorVirtualDesktopCoordinates(t *testing.T) {
	// Secondary monitor placed to the LEFT of primary: [-1920..0, 0..1080], Primary: [0..1920, 0..1080]
	virt := VirtualDesktopBounds{Left: -1920, Top: 0, Width: 3840, Height: 1080}
	leftMon := DisplayInfo{Index: 1, ID: 10, Left: -1920, Top: 0, Width: 1920, Height: 1080}
	mainMon := DisplayInfo{Index: 2, ID: 20, Left: 0, Top: 0, Width: 1920, Height: 1080, Main: true}

	ax0, ay0 := normalizedToAbsoluteWin32(0.0, 0.0, leftMon, virt)
	if ax0 != 0 || ay0 != 0 {
		t.Fatalf("expected (0,0) on far-left monitor origin, got (%d,%d)", ax0, ay0)
	}
	axMid, ayMid := normalizedToAbsoluteWin32(0.5, 0.5, mainMon, virt)
	if axMid < 48000 || axMid > 50000 || ayMid < 32000 || ayMid > 33500 {
		t.Fatalf("unexpected center on right monitor: (%d,%d)", axMid, ayMid)
	}
}

func TestWinVKMapping(t *testing.T) {
	cases := map[string]uint16{
		"KeyA":       0x41,
		"Enter":      vkReturn,
		"ArrowLeft":  vkLeft,
		"ControlLeft": vkLControl,
		"F4":         0x73,
	}
	for code, want := range cases {
		got, ok := lookupWinVK(code)
		if !ok || got != want {
			t.Fatalf("code %q: want 0x%X, got 0x%X (ok=%v)", code, want, got, ok)
		}
	}
}

func TestLANSignalingAuthWebAndPair(t *testing.T) {
	cfg := HostConfig{
		DeviceID:     "884129305",
		DeviceName:   "Office-Win11",
		PairPassword: "ABCD2345",
		LANPort:      19765,
	}
	holder := newSessionHolder("auto", 60)
	h := buildLANSignalingHandler(
		func() HostConfig { return cfg },
		func(next HostConfig) error { cfg = next; return nil },
		func() (string, int) { return "192.168.1.50", 19765 },
		func() bool { return false },
		"",
		holder,
	)
	ts := httptest.NewServer(h)
	defer ts.Close()

	// 1. /api/health
	resp, err := http.Get(ts.URL + "/api/health")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("health failed: %v", err)
	}
	_ = resp.Body.Close()

	// 2. /api/auth (Web client) rejects wrong password & accepts right password
	badResp, _ := http.Post(ts.URL+"/api/auth", "application/json", strings.NewReader(`{"password":"WRONG"}`))
	if badResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for wrong password, got %d", badResp.StatusCode)
	}
	_ = badResp.Body.Close()

	okResp, err := http.Post(ts.URL+"/api/auth", "application/json", strings.NewReader(`{"password":"ABCD2345"}`))
	if err != nil || okResp.StatusCode != 200 {
		t.Fatalf("/api/auth failed: %v", err)
	}
	var authBody ICEResponse
	_ = json.NewDecoder(okResp.Body).Decode(&authBody)
	_ = okResp.Body.Close()
	if authBody.WSToken == "" {
		t.Fatalf("expected non-empty ws_token")
	}

	// 3. /api/pair/auth (iOS / Mac QR pairing)
	pairResp, err := http.Post(ts.URL+"/api/pair/auth", "application/json", strings.NewReader(`{"device_id":"884129305","password":"ABCD2345"}`))
	if err != nil || pairResp.StatusCode != 200 {
		t.Fatalf("/api/pair/auth failed: %v", err)
	}
	_ = pairResp.Body.Close()

	// 4. WebSocket connection with token receives initial devices list
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/ws?role=controller&id=test1&token=" + authBody.WSToken
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, nil)
	if err != nil {
		t.Fatalf("ws dial failed: %v", err)
	}
	defer conn.Close()

	var msg struct {
		Type    string `json:"type"`
		Devices []struct {
			ID   string `json:"id"`
			Name string `json:"name"`
			OS   string `json:"os"`
		} `json:"devices"`
	}
	if err := conn.ReadJSON(&msg); err != nil {
		t.Fatalf("ws read failed: %v", err)
	}
	if msg.Type != "devices" || len(msg.Devices) != 1 || msg.Devices[0].ID != "884129305" || msg.Devices[0].OS != "windows" {
		t.Fatalf("unexpected initial devices payload: %+v", msg)
	}
}
