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

func TestLANSignalingAuthAndDeviceDiscovery(t *testing.T) {
	holder := &sessionHolder{}
	stopApp := make(chan struct{})
	defer close(stopApp)

	handler := buildLANSignalingHandler("842917305", "Test Mac", "K7M9P4X2", "/nonexistent", holder, stopApp)
	srv := httptest.NewServer(handler)
	defer srv.Close()

	// 1. Health check
	resp, err := http.Get(srv.URL + "/api/health")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("health check failed: err=%v status=%v", err, resp)
	}
	var health map[string]any
	_ = json.NewDecoder(resp.Body).Decode(&health)
	resp.Body.Close()
	if health["mode"] != "lan" || health["device_id"] != "842917305" {
		t.Fatalf("unexpected health payload: %+v", health)
	}

	// 2. Wrong password -> 401
	badBody, _ := json.Marshal(map[string]string{"device_id": "842917305", "password": "WRONG"})
	badResp, err := http.Post(srv.URL+"/api/pair/auth", "application/json", bytes.NewReader(badBody))
	if err != nil || badResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for wrong password, got err=%v status=%v", err, badResp)
	}
	badResp.Body.Close()

	// 3. Valid pair auth (with spaced code) -> 200 + ws_token
	okBody, _ := json.Marshal(map[string]string{"device_id": "842 917 305", "password": "K7M9P4X2"})
	okResp, err := http.Post(srv.URL+"/api/pair/auth", "application/json", bytes.NewReader(okBody))
	if err != nil || okResp.StatusCode != 200 {
		t.Fatalf("pair auth failed: err=%v status=%v", err, okResp)
	}
	var authRes struct {
		OK      bool   `json:"ok"`
		Mode    string `json:"mode"`
		WSToken string `json:"ws_token"`
	}
	_ = json.NewDecoder(okResp.Body).Decode(&authRes)
	okResp.Body.Close()
	if !authRes.OK || authRes.Mode != "lan" || authRes.WSToken == "" {
		t.Fatalf("unexpected pair auth result: %+v", authRes)
	}

	// 4. WebSocket connect with token -> immediately receives this Mac in devices list
	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/ws?role=controller&id=iphone-test"
	conn, _, err := websocket.DefaultDialer.Dial(wsURL, http.Header{"X-Remote-Token": []string{authRes.WSToken}})
	if err != nil {
		t.Fatalf("ws dial failed: %v", err)
	}
	defer conn.Close()

	_, raw, err := conn.ReadMessage()
	if err != nil {
		t.Fatalf("ws read failed: %v", err)
	}
	if !strings.Contains(string(raw), "842917305") || !strings.Contains(string(raw), "Test Mac") {
		t.Fatalf("expected device payload on LAN WS connect, got: %s", string(raw))
	}
}
