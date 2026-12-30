package main

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func TestPublicPairingTenantIsolationAndNoTURNLeak(t *testing.T) {
	cfg := Config{
		Password:           "master-secret",
		TurnHost:           "1.2.3.4",
		TurnPort:           "3478",
		TurnSecret:         "super-secret-turn",
		WebDir:             ".",
		AllowPublicPairing: true,
	}
	hub := newHub()
	limiter := newAuthLimiter()
	srv := httptest.NewServer(buildServerHandler(cfg, hub, limiter))
	defer srv.Close()

	wsBase := "ws" + strings.TrimPrefix(srv.URL, "http")

	// 1. Register public Agent A (842917305) without master password
	hashA := computePairPassHash("842917305", "PASS-AAAA")
	hdrA := http.Header{"X-Pair-Pass-Hash": []string{hashA}}
	connA, _, err := websocket.DefaultDialer.Dial(wsBase+"/ws?role=agent&public=1&id=842917305&name=Mac-A&os=darwin", hdrA)
	if err != nil {
		t.Fatalf("agent A dial failed: %v", err)
	}
	defer connA.Close()

	// 2. Register public Agent B (918273645)
	hashB := computePairPassHash("918273645", "PASS-BBBB")
	hdrB := http.Header{"X-Pair-Pass-Hash": []string{hashB}}
	connB, _, err := websocket.DefaultDialer.Dial(wsBase+"/ws?role=agent&public=1&id=918273645&name=Mac-B&os=darwin", hdrB)
	if err != nil {
		t.Fatalf("agent B dial failed: %v", err)
	}
	defer connB.Close()

	time.Sleep(40 * time.Millisecond)

	// 3. Hijack attempt on Agent A with wrong hash must be rejected
	badHdr := http.Header{"X-Pair-Pass-Hash": []string{computePairPassHash("842917305", "WRONG-PASS")}}
	hijackConn, _, err := websocket.DefaultDialer.Dial(wsBase+"/ws?role=agent&public=1&id=842917305&name=Evil", badHdr)
	if err == nil {
		_, raw, rerr := hijackConn.ReadMessage()
		hijackConn.Close()
		if rerr != nil || !strings.Contains(string(raw), "device_id_in_use") {
			t.Fatalf("expected device_id_in_use error on hijack, got err=%v raw=%s", rerr, string(raw))
		}
	}

	// 4. Controller pairs with Agent A via /api/pair/auth (with spaces in device code!)
	body, _ := json.Marshal(map[string]string{
		"device_id": "842 917 305",
		"password":  "PASS-AAAA",
	})
	resp, err := http.Post(srv.URL+"/api/pair/auth", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatalf("pair auth request failed: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatalf("expected 200 from /api/pair/auth, got %d", resp.StatusCode)
	}
	var authRes struct {
		OK         bool        `json:"ok"`
		DeviceID   string      `json:"device_id"`
		WSToken    string      `json:"ws_token"`
		ICEServers []ICEServer `json:"ice_servers"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&authRes); err != nil {
		t.Fatalf("decode pair auth failed: %v", err)
	}
	if !authRes.OK || authRes.DeviceID != "842917305" || authRes.WSToken == "" {
		t.Fatalf("unexpected pair auth response: %+v", authRes)
	}
	// Verify NO paid TURN server leaked to public paired session
	for _, s := range authRes.ICEServers {
		if s.Credential != "" {
			t.Fatalf("public pairing leaked TURN credential: %+v", s)
		}
		for _, u := range s.URLs {
			if strings.HasPrefix(u, "turn:") {
				t.Fatalf("public pairing leaked TURN URL: %s", u)
			}
		}
	}

	// 5. Scoped controller connects and MUST ONLY see Agent A (never Agent B)
	ctrlHdr := http.Header{"X-Remote-Token": []string{authRes.WSToken}}
	ctrlConn, _, err := websocket.DefaultDialer.Dial(wsBase+"/ws?role=controller&id=iphone-a", ctrlHdr)
	if err != nil {
		t.Fatalf("controller dial failed: %v", err)
	}
	defer ctrlConn.Close()

	_, raw, err := ctrlConn.ReadMessage()
	if err != nil {
		t.Fatalf("controller read devices failed: %v", err)
	}
	var devMsg SignalMessage
	_ = json.Unmarshal(raw, &devMsg)
	var devs []DeviceInfo
	_ = json.Unmarshal(devMsg.Payload, &devs)
	if len(devs) != 1 || devs[0].ID != "842917305" {
		t.Fatalf("expected strictly 1 scoped device (842917305), got %+v", devs)
	}

	// 6. Scoped controller trying to route signal to Agent B must get forbidden_target
	_ = ctrlConn.WriteJSON(SignalMessage{Type: "offer", TargetID: "918273645"})
	_, rawErr, err := ctrlConn.ReadMessage()
	if err != nil || !strings.Contains(string(rawErr), "forbidden_target") {
		t.Fatalf("expected forbidden_target when cross-routing, got err=%v raw=%s", err, string(rawErr))
	}

	// 7. Legacy global controller MUST NOT see public agents
	legacyResp, err := http.Post(srv.URL+"/api/auth", "application/json", bytes.NewReader([]byte(`{"password":"master-secret"}`)))
	if err != nil || legacyResp.StatusCode != 200 {
		t.Fatalf("legacy auth failed: err=%v status=%v", err, legacyResp)
	}
	var legacyRes struct {
		WSToken    string      `json:"ws_token"`
		ICEServers []ICEServer `json:"ice_servers"`
	}
	_ = json.NewDecoder(legacyResp.Body).Decode(&legacyRes)
	legacyResp.Body.Close()

	hasTURN := false
	for _, s := range legacyRes.ICEServers {
		if s.Credential != "" {
			hasTURN = true
		}
	}
	if !hasTURN {
		t.Fatalf("expected legacy global auth to still receive TURN credentials")
	}

	legacyCtrl, _, err := websocket.DefaultDialer.Dial(wsBase+"/ws?role=controller&id=legacy-1", http.Header{"X-Remote-Token": []string{legacyRes.WSToken}})
	if err != nil {
		t.Fatalf("legacy controller dial failed: %v", err)
	}
	defer legacyCtrl.Close()
	_, rawLegacy, _ := legacyCtrl.ReadMessage()
	var legacyMsg SignalMessage
	_ = json.Unmarshal(rawLegacy, &legacyMsg)
	var legacyDevs []DeviceInfo
	_ = json.Unmarshal(legacyMsg.Payload, &legacyDevs)
	if len(legacyDevs) != 0 {
		t.Fatalf("expected legacy controller to see 0 public agents, got %+v", legacyDevs)
	}
}
