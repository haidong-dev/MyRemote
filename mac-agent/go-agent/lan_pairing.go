package main

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
	"github.com/pion/webrtc/v4"
)

// HostConfig is persisted at ~/Library/Application Support/MyRemote/host-config.json
// so users can double-click MyRemoteAgent.app and pair immediately via QR code / LAN discovery.
type HostConfig struct {
	DeviceID       string `json:"device_id"`
	DeviceName     string `json:"device_name"`
	PairPassword   string `json:"pair_password"`
	LANPort        int    `json:"lan_port"`
	SignalServer   string `json:"signal_server"`
	ServerPassword string `json:"server_password"`
	AIAPIKey       string `json:"ai_api_key"`
	AIBaseURL      string `json:"ai_base_url"`
	AIModel        string `json:"ai_model"`
	AIWorkDir      string `json:"ai_workdir"`
}

var (
	lanBoundPort atomic.Int32
	lanBoundIP   atomic.Value // string
	activeDevID  atomic.Value // string
	activeSignal atomic.Value // string
)

func hostConfigPath() string {
	return filepath.Join(myRemoteSupportDir(), "host-config.json")
}

func randomNineDigitCode() string {
	n, err := rand.Int(rand.Reader, big.NewInt(900000000))
	if err != nil {
		return fmt.Sprintf("%09d", time.Now().UnixNano()%900000000+100000000)
	}
	return fmt.Sprintf("%09d", n.Int64()+100000000)
}

func randomPairPassword(length int) string {
	// Unambiguous uppercase + digit alphabet (omits 0/O/1/I/L)
	const alphabet = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
	out := make([]byte, length)
	max := big.NewInt(int64(len(alphabet)))
	for i := range out {
		n, err := rand.Int(rand.Reader, max)
		if err != nil {
			out[i] = alphabet[int(time.Now().UnixNano()+int64(i))%len(alphabet)]
		} else {
			out[i] = alphabet[n.Int64()]
		}
	}
	return string(out)
}

func cleanDefaultDeviceName() string {
	h, err := os.Hostname()
	if err != nil || strings.TrimSpace(h) == "" {
		return "My Mac"
	}
	h = strings.TrimSuffix(strings.TrimSpace(h), ".local")
	return h
}

func loadOrCreateHostConfig() HostConfig {
	cfg := HostConfig{}
	p := hostConfigPath()
	changed := false
	if raw, err := os.ReadFile(p); err == nil {
		_ = json.Unmarshal(raw, &cfg)
	} else {
		changed = true
	}
	if strings.TrimSpace(cfg.DeviceID) == "" {
		cfg.DeviceID = randomNineDigitCode()
		changed = true
	}
	if strings.TrimSpace(cfg.DeviceName) == "" {
		cfg.DeviceName = cleanDefaultDeviceName()
		changed = true
	}
	if strings.TrimSpace(cfg.PairPassword) == "" {
		cfg.PairPassword = randomPairPassword(8)
		changed = true
	}
	if cfg.LANPort <= 0 {
		cfg.LANPort = 19765
		changed = true
	}
	if changed {
		_ = saveHostConfig(cfg)
	}
	return cfg
}

func saveHostConfig(cfg HostConfig) error {
	dir, err := ensureSupportDir()
	if err != nil {
		return err
	}
	raw, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, "host-config-*.tmp")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	if _, err := tmp.Write(raw); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpPath)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	_ = os.Chmod(tmpPath, 0600)
	if err := os.Rename(tmpPath, hostConfigPath()); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	return nil
}

func applyHostConfigEnv(cfg HostConfig) {
	if cfg.AIAPIKey != "" && os.Getenv("MYREMOTE_AI_API_KEY") == "" {
		_ = os.Setenv("MYREMOTE_AI_API_KEY", cfg.AIAPIKey)
	}
	if cfg.AIBaseURL != "" && os.Getenv("MYREMOTE_AI_BASE_URL") == "" {
		_ = os.Setenv("MYREMOTE_AI_BASE_URL", cfg.AIBaseURL)
	}
	if cfg.AIModel != "" && os.Getenv("MYREMOTE_AI_MODEL") == "" {
		_ = os.Setenv("MYREMOTE_AI_MODEL", cfg.AIModel)
	}
	if cfg.AIWorkDir != "" && os.Getenv("MYREMOTE_AI_WORKDIR") == "" {
		_ = os.Setenv("MYREMOTE_AI_WORKDIR", cfg.AIWorkDir)
	}
}

func computePairPassHash(deviceID, pairPass string) string {
	devID := strings.ReplaceAll(strings.ReplaceAll(strings.TrimSpace(deviceID), " ", ""), "-", "")
	sum := sha256.Sum256([]byte(devID + ":" + strings.TrimSpace(pairPass)))
	return hex.EncodeToString(sum[:])
}

// detectPrimaryLANIPv4 returns the best non-loopback, non-overlay private IPv4 address for LAN QR pairing.
func detectPrimaryLANIPv4() string {
	// Prefer the interface routed to the default gateway (UDP dial does not send packets)
	if conn, err := net.Dial("udp", "1.1.1.1:80"); err == nil {
		if addr, ok := conn.LocalAddr().(*net.UDPAddr); ok && addr.IP != nil {
			ip4 := addr.IP.To4()
			if ip4 != nil && !ip4.IsLoopback() && !isBlockedOverlayIP(ip4) {
				_ = conn.Close()
				return ip4.String()
			}
		}
		_ = conn.Close()
	}
	ifaces, err := net.Interfaces()
	if err != nil {
		return ""
	}
	var fallback string
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		if strings.HasPrefix(iface.Name, "utun") || strings.HasPrefix(iface.Name, "llw") || strings.HasPrefix(iface.Name, "awdl") {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			var ip net.IP
			switch v := a.(type) {
			case *net.IPNet:
				ip = v.IP
			case *net.IPAddr:
				ip = v.IP
			}
			ip4 := ip.To4()
			if ip4 == nil || ip4.IsLoopback() || ip4.IsLinkLocalUnicast() || isBlockedOverlayIP(ip4) {
				continue
			}
			if strings.HasPrefix(iface.Name, "en") {
				return ip4.String()
			}
			if fallback == "" {
				fallback = ip4.String()
			}
		}
	}
	return fallback
}

type lanAuthLimiter struct {
	mu      sync.Mutex
	buckets map[string][]time.Time
}

func (l *lanAuthLimiter) isBlocked(ip string) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := time.Now()
	cutoff := now.Add(-1 * time.Minute)
	arr := l.buckets[ip]
	kept := arr[:0]
	for _, ts := range arr {
		if ts.After(cutoff) {
			kept = append(kept, ts)
		}
	}
	if len(kept) == 0 {
		delete(l.buckets, ip)
		return false
	}
	l.buckets[ip] = kept
	return len(kept) >= 15
}

func (l *lanAuthLimiter) recordFail(ip string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.buckets[ip] = append(l.buckets[ip], time.Now())
}

// buildLANSignalingHandler exposes a self-contained local signaling HTTP+WS server
// implementing the exact same /api/health, /api/pair/auth, /api/ice, and /ws protocol
// so iPhone clients on the same Wi-Fi (or Tailscale) can connect with ZERO cloud servers.
func buildLANSignalingHandler(
	deviceID, deviceName, pairPassword, helperPath string,
	holder *sessionHolder,
	stopApp <-chan struct{},
) http.Handler {
	secret := make([]byte, 32)
	_, _ = rand.Read(secret)
	secretKey := hex.EncodeToString(secret)

	limiter := &lanAuthLimiter{buckets: make(map[string][]time.Time)}
	upgrader := websocket.Upgrader{
		ReadBufferSize:  16 * 1024,
		WriteBufferSize: 16 * 1024,
		CheckOrigin:     func(r *http.Request) bool { return true },
	}

	issueToken := func(ttl time.Duration) (string, int64) {
		exp := time.Now().Add(ttl).Unix()
		expStr := strconv.FormatInt(exp, 10)
		encodedID := base64.RawURLEncoding.EncodeToString([]byte(deviceID))
		mac := hmac.New(sha256.New, []byte("lan:"+secretKey))
		mac.Write([]byte(expStr + ":dev:" + encodedID))
		return expStr + "." + encodedID + "." + hex.EncodeToString(mac.Sum(nil)), exp
	}

	verifyToken := func(token string) bool {
		parts := strings.Split(token, ".")
		if len(parts) != 3 {
			return false
		}
		exp, err := strconv.ParseInt(parts[0], 10, 64)
		if err != nil || time.Now().Unix() > exp {
			return false
		}
		mac := hmac.New(sha256.New, []byte("lan:"+secretKey))
		mac.Write([]byte(parts[0] + ":dev:" + parts[1]))
		expected := hex.EncodeToString(mac.Sum(nil))
		return subtle.ConstantTimeCompare([]byte(expected), []byte(parts[2])) == 1
	}

	checkPairPass := func(provided string) bool {
		if pairPassword == "" || strings.TrimSpace(provided) == "" {
			return false
		}
		return subtle.ConstantTimeCompare([]byte(strings.TrimSpace(pairPassword)), []byte(strings.TrimSpace(provided))) == 1
	}

	authorizeReq := func(r *http.Request) bool {
		if tok := r.Header.Get("X-Remote-Token"); tok != "" && verifyToken(tok) {
			return true
		}
		if tok := r.URL.Query().Get("token"); tok != "" && verifyToken(tok) {
			return true
		}
		if pass := r.Header.Get("X-Remote-Pass"); pass != "" && checkPairPass(pass) {
			return true
		}
		if pass := r.URL.Query().Get("pass"); pass != "" && checkPairPass(pass) {
			return true
		}
		return false
	}

	remoteIP := func(r *http.Request) string {
		h, _, err := net.SplitHostPort(r.RemoteAddr)
		if err != nil {
			return r.RemoteAddr
		}
		return h
	}

	lanICEServers := func() []webrtc.ICEServer {
		// On LAN, host candidates connect directly with 0 external round-trips; STUN is kept only as lightweight fallback.
		return []webrtc.ICEServer{
			{URLs: []string{"stun:stun.miwifi.com:3478", "stun:stun.qq.com:3478"}},
		}
	}

	devicePayload := func() map[string]any {
		pct, charging := readMacBattery()
		return map[string]any{
			"id":           deviceID,
			"name":         deviceName,
			"os":           runtime.GOOS,
			"version":      agentVersion,
			"battery":      pct,
			"charging":     charging,
			"connected_at": time.Now().Unix(),
		}
	}

	mux := http.NewServeMux()

	mux.HandleFunc("/api/health", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":          true,
			"mode":        "lan",
			"device_id":   deviceID,
			"device_name": deviceName,
			"version":     agentVersion,
		})
	})

	handlePairAuth := func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		ip := remoteIP(r)
		if limiter.isBlocked(ip) {
			http.Error(w, "too many attempts", http.StatusTooManyRequests)
			return
		}
		var body struct {
			DeviceID string `json:"device_id"`
			Password string `json:"password"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&body); err != nil {
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}
		if body.DeviceID != "" {
			cleanID := strings.ReplaceAll(strings.ReplaceAll(strings.TrimSpace(body.DeviceID), " ", ""), "-", "")
			if cleanID != deviceID {
				limiter.recordFail(ip)
				http.Error(w, "device_mismatch", http.StatusNotFound)
				return
			}
		}
		if !checkPairPass(body.Password) {
			limiter.recordFail(ip)
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusUnauthorized)
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": "invalid_password"})
			return
		}
		tok, exp := issueToken(12 * time.Hour)
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":                  true,
			"mode":                "lan",
			"device_id":           deviceID,
			"device":              devicePayload(),
			"ice_servers":         lanICEServers(),
			"ice_expires_at":      time.Now().Add(24 * time.Hour).Unix(),
			"ws_token":            tok,
			"ws_token_expires_at": exp,
		})
	}
	mux.HandleFunc("/api/pair/auth", handlePairAuth)
	mux.HandleFunc("/api/auth", handlePairAuth)

	mux.HandleFunc("/api/ice", func(w http.ResponseWriter, r *http.Request) {
		ip := remoteIP(r)
		if limiter.isBlocked(ip) {
			http.Error(w, "too many attempts", http.StatusTooManyRequests)
			return
		}
		if !authorizeReq(r) {
			limiter.recordFail(ip)
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		tok, exp := issueToken(12 * time.Hour)
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ice_servers":         lanICEServers(),
			"ice_expires_at":      time.Now().Add(24 * time.Hour).Unix(),
			"ws_token":            tok,
			"ws_token_expires_at": exp,
		})
	})

	mux.HandleFunc("/ws", func(w http.ResponseWriter, r *http.Request) {
		ip := remoteIP(r)
		if limiter.isBlocked(ip) {
			http.Error(w, "too many attempts", http.StatusTooManyRequests)
			return
		}
		if !authorizeReq(r) {
			limiter.recordFail(ip)
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		ctrlID := strings.TrimSpace(r.URL.Query().Get("id"))
		if ctrlID == "" {
			ctrlID = fmt.Sprintf("lan-ctrl-%d", time.Now().UnixNano())
		}

		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer conn.Close()

		var writeMu sync.Mutex
		sendMsg := func(msg SignalMessage) {
			data, err := json.Marshal(msg)
			if err != nil {
				return
			}
			writeMu.Lock()
			_ = conn.SetWriteDeadline(time.Now().Add(8 * time.Second))
			err = conn.WriteMessage(websocket.TextMessage, data)
			writeMu.Unlock()
			if err != nil {
				_ = conn.Close()
			}
		}

		// Immediately push this Mac's device info so iOS client shows it online at once
		devsBytes, _ := json.Marshal([]map[string]any{devicePayload()})
		sendMsg(SignalMessage{Type: "devices", Payload: devsBytes})

		stopConn := make(chan struct{})
		defer close(stopConn)
		go func() {
			t := time.NewTicker(15 * time.Second)
			defer t.Stop()
			for {
				select {
				case <-stopConn:
					return
				case <-stopApp:
					_ = conn.Close()
					return
				case <-t.C:
					writeMu.Lock()
					_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
					err := conn.WriteMessage(websocket.PingMessage, nil)
					writeMu.Unlock()
					if err != nil {
						return
					}
				}
			}
		}()

		sigQueue := make(chan SignalMessage, 128)
		go func() {
			for {
				select {
				case <-stopConn:
					return
				case msg := <-sigQueue:
					msg.FromID = ctrlID
					handleIncomingSignal(
						msg,
						deviceName,
						helperPath,
						holder,
						sendMsg,
						func(bool) []webrtc.ICEServer { return lanICEServers() },
					)
				}
			}
		}()

		conn.SetReadLimit(512 * 1024)
		_ = conn.SetReadDeadline(time.Now().Add(45 * time.Second))
		conn.SetPongHandler(func(string) error {
			_ = conn.SetReadDeadline(time.Now().Add(45 * time.Second))
			return nil
		})

		for {
			_, raw, err := conn.ReadMessage()
			if err != nil {
				return
			}
			_ = conn.SetReadDeadline(time.Now().Add(45 * time.Second))
			var msg SignalMessage
			if err := json.Unmarshal(raw, &msg); err != nil {
				continue
			}
			if msg.Type == "ping" {
				sendMsg(SignalMessage{Type: "pong"})
				continue
			}
			select {
			case sigQueue <- msg:
			case <-stopConn:
				return
			default:
			}
		}
	})

	return mux
}

func startLANSignalingServer(
	preferredPort int,
	deviceID, deviceName, pairPassword, helperPath string,
	holder *sessionHolder,
	stopApp <-chan struct{},
) (int, error) {
	if preferredPort <= 0 {
		return 0, nil
	}
	ln, err := net.Listen("tcp", fmt.Sprintf("0.0.0.0:%d", preferredPort))
	if err != nil {
		// Fall back to an ephemeral port if preferredPort is occupied
		ln, err = net.Listen("tcp", "0.0.0.0:0")
		if err != nil {
			return 0, err
		}
	}
	actualPort := ln.Addr().(*net.TCPAddr).Port
	lanBoundPort.Store(int32(actualPort))
	lanBoundIP.Store(detectPrimaryLANIPv4())

	handler := buildLANSignalingHandler(deviceID, deviceName, pairPassword, helperPath, holder, stopApp)
	srv := &http.Server{
		Handler:           handler,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	go func() {
		<-stopApp
		_ = srv.Close()
	}()
	go func() {
		// Refresh LAN IP periodically in case Mac switches Wi-Fi networks
		t := time.NewTicker(15 * time.Second)
		defer t.Stop()
		for {
			select {
			case <-stopApp:
				return
			case <-t.C:
				if ip := detectPrimaryLANIPv4(); ip != "" {
					lanBoundIP.Store(ip)
				}
			}
		}
	}()
	go func() {
		log.Printf("[lan] direct LAN signaling listening on %s:%d (device_id=%s)", detectPrimaryLANIPv4(), actualPort, deviceID)
		if err := srv.Serve(ln); err != nil && err != http.ErrServerClosed {
			log.Printf("[lan] server stopped: %v", err)
		}
	}()

	return actualPort, nil
}
