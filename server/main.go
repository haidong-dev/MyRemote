package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/gorilla/websocket"
)

type Config struct {
	ListenAddr         string
	Password           string
	TokenSecret        string
	TurnHost           string
	TurnPort           string
	TurnSecret         string
	WebDir             string
	AllowPublicPairing bool
}

type SignalMessage struct {
	Type       string          `json:"type"`
	TargetID   string          `json:"target_id,omitempty"`
	FromID     string          `json:"from_id,omitempty"`
	Session    string          `json:"session_id,omitempty"`
	Portrait   bool            `json:"portrait,omitempty"`
	Codec      string          `json:"codec,omitempty"`
	IceRestart bool            `json:"ice_restart,omitempty"`
	DisplayID  uint32          `json:"display_id,omitempty"`
	AuxStream  bool            `json:"aux_stream,omitempty"`
	Payload    json.RawMessage `json:"payload,omitempty"`
}

type DeviceInfo struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	OS          string `json:"os"`
	Width       int    `json:"width,omitempty"`
	Height      int    `json:"height,omitempty"`
	Version     string `json:"version,omitempty"`
	Battery     int    `json:"battery,omitempty"`
	Charging    bool   `json:"charging,omitempty"`
	ConnectedAt int64  `json:"connected_at"`
}

type Client struct {
	id              string
	role            string // "agent" or "controller"
	info            DeviceInfo
	isPublic        bool   // true for public device-code paired agents/controllers
	pairPassHash    string // sha256(deviceID + ":" + pairPass) hex (agent)
	allowedDeviceID string // non-empty scopes a controller to strictly 1 device ID
	conn            *websocket.Conn
	sendCh          chan []byte
	probeCh         chan struct{}
	lastActivity    atomic.Int64
	done            chan struct{}
	closeOnce       sync.Once
}

func (c *Client) touch() {
	c.lastActivity.Store(time.Now().UnixNano())
}

func (c *Client) send(data []byte) bool {
	select {
	case <-c.done:
		return false
	default:
	}
	select {
	case c.sendCh <- data:
		return true
	case <-c.done:
		return false
	default:
		return false
	}
}

func (c *Client) close() {
	c.closeOnce.Do(func() {
		close(c.done)
		// Give write pump a brief window to flush CloseMessage before hard-closing the underlying socket
		go func() {
			time.Sleep(150 * time.Millisecond)
			_ = c.conn.Close()
		}()
	})
}

type Hub struct {
	mu          sync.RWMutex
	agents      map[string]*Client
	controllers map[string]*Client
}

func newHub() *Hub {
	return &Hub{
		agents:      make(map[string]*Client),
		controllers: make(map[string]*Client),
	}
}

func (h *Hub) register(c *Client) error {
	var replaced *Client
	h.mu.Lock()
	if c.role == "agent" {
		if old, ok := h.agents[c.id]; ok {
			// Prevent hijacking an online public device ID with a different pairing password hash
			if old.isPublic || c.isPublic {
				sameSecret := old.pairPassHash != "" && c.pairPassHash != "" &&
					subtle.ConstantTimeCompare([]byte(old.pairPassHash), []byte(c.pairPassHash)) == 1
				if !sameSecret {
					h.mu.Unlock()
					return fmt.Errorf("device_id_in_use")
				}
			}
			replaced = old
		}
		h.agents[c.id] = c
		log.Printf("[hub] agent online: id=%s name=%s public=%v", c.id, c.info.Name, c.isPublic)
	} else {
		if old, ok := h.controllers[c.id]; ok {
			replaced = old
		}
		h.controllers[c.id] = c
		log.Printf("[hub] controller online: id=%s scope=%q", c.id, c.allowedDeviceID)
	}
	h.mu.Unlock()
	if replaced != nil {
		replaced.close()
	}
	if c.role == "agent" {
		h.broadcastDevicesForAgent(c.id, c.isPublic)
	}
	return nil
}

func (h *Hub) unregister(c *Client) {
	h.mu.Lock()
	if c.role == "agent" {
		if cur, ok := h.agents[c.id]; ok && cur == c {
			delete(h.agents, c.id)
			log.Printf("[hub] agent offline: id=%s name=%s", c.id, c.info.Name)
		}
	} else {
		if cur, ok := h.controllers[c.id]; ok && cur == c {
			delete(h.controllers, c.id)
			log.Printf("[hub] controller offline: id=%s", c.id)
		}
	}
	h.mu.Unlock()
	if c.role == "agent" {
		h.broadcastDevicesForAgent(c.id, c.isPublic)
	}
}

func (h *Hub) getAgent(id string) *Client {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return h.agents[id]
}

func (h *Hub) deviceListJSONFor(ctrl *Client) []byte {
	h.mu.RLock()
	list := make([]DeviceInfo, 0, 4)
	if ctrl != nil && ctrl.allowedDeviceID != "" {
		if a, ok := h.agents[ctrl.allowedDeviceID]; ok {
			list = append(list, a.info)
		}
	} else {
		for _, a := range h.agents {
			if !a.isPublic {
				list = append(list, a.info)
			}
		}
	}
	h.mu.RUnlock()
	payload, _ := json.Marshal(list)
	msg, _ := json.Marshal(SignalMessage{
		Type:    "devices",
		Payload: payload,
	})
	return msg
}

func (h *Hub) broadcastDevicesForAgent(agentID string, isPublic bool) {
	h.mu.RLock()
	ctrls := make([]*Client, 0, len(h.controllers))
	for _, ctrl := range h.controllers {
		if ctrl.allowedDeviceID != "" {
			if ctrl.allowedDeviceID == agentID {
				ctrls = append(ctrls, ctrl)
			}
		} else if !isPublic {
			ctrls = append(ctrls, ctrl)
		}
	}
	h.mu.RUnlock()
	for _, ctrl := range ctrls {
		ctrl.send(h.deviceListJSONFor(ctrl))
	}
}

func (h *Hub) probeAgentsFor(ctrl *Client) {
	h.mu.RLock()
	var agents []*Client
	if ctrl != nil && ctrl.allowedDeviceID != "" {
		if a, ok := h.agents[ctrl.allowedDeviceID]; ok {
			agents = append(agents, a)
		}
	} else {
		for _, a := range h.agents {
			if !a.isPublic {
				agents = append(agents, a)
			}
		}
	}
	h.mu.RUnlock()
	for _, a := range agents {
		select {
		case a.probeCh <- struct{}{}:
		case <-a.done:
		default:
		}
	}
}

func (h *Hub) closeAll() {
	h.mu.Lock()
	all := make([]*Client, 0, len(h.agents)+len(h.controllers))
	for _, a := range h.agents {
		all = append(all, a)
	}
	for _, c := range h.controllers {
		all = append(all, c)
	}
	h.mu.Unlock()
	for _, c := range all {
		c.close()
	}
}

func (h *Hub) route(from *Client, msg SignalMessage) {
	msg.FromID = from.id
	data, err := json.Marshal(msg)
	if err != nil {
		return
	}
	h.mu.RLock()
	var target *Client
	if from.role == "controller" {
		if from.allowedDeviceID != "" && msg.TargetID != from.allowedDeviceID {
			h.mu.RUnlock()
			errPayload, _ := json.Marshal(map[string]string{"error": "forbidden_target", "target_id": msg.TargetID})
			errMsg, _ := json.Marshal(SignalMessage{Type: "error", Payload: errPayload})
			from.send(errMsg)
			return
		}
		target = h.agents[msg.TargetID]
		if target != nil && from.allowedDeviceID == "" && target.isPublic {
			target = nil
		}
	} else {
		target = h.controllers[msg.TargetID]
		if target != nil && from.isPublic && target.allowedDeviceID != from.id {
			target = nil
		}
	}
	h.mu.RUnlock()

	if target == nil {
		// Transient agent WS reconnects must never trigger target_offline storms for trickle ICE, disconnect, or input_fallback
		if msg.Type == "input_fallback" || msg.Type == "ice" || msg.Type == "disconnect" {
			return
		}
		errPayload, _ := json.Marshal(map[string]string{"error": "target_offline", "target_id": msg.TargetID})
		errMsg, _ := json.Marshal(SignalMessage{Type: "error", Payload: errPayload})
		from.send(errMsg)
		return
	}
	if !target.send(data) {
		log.Printf("[hub] send buffer full or closed for %s", target.id)
	}
}

// Simple per-IP failed auth rate limiter to prevent brute-force attacks
type authLimiter struct {
	mu      sync.Mutex
	buckets map[string][]time.Time
}

func newAuthLimiter() *authLimiter {
	return &authLimiter{buckets: make(map[string][]time.Time)}
}

func clientIP(r *http.Request) string {
	// Prefer X-Real-IP set by local Nginx over client-spoofable X-Forwarded-For
	if xri := strings.TrimSpace(r.Header.Get("X-Real-IP")); xri != "" {
		return xri
	}
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		if idx := strings.IndexByte(xff, ','); idx > 0 {
			return strings.TrimSpace(xff[:idx])
		}
		return strings.TrimSpace(xff)
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

func (l *authLimiter) isBlocked(ip string) bool {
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

func (l *authLimiter) recordFail(ip string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := time.Now()
	l.buckets[ip] = append(l.buckets[ip], now)
	if len(l.buckets) > 4096 {
		cutoff := now.Add(-2 * time.Minute)
		for k, arr := range l.buckets {
			if len(arr) == 0 || arr[len(arr)-1].Before(cutoff) {
				delete(l.buckets, k)
			}
		}
	}
}

var upgrader = websocket.Upgrader{
	ReadBufferSize:  16 * 1024,
	WriteBufferSize: 16 * 1024,
	CheckOrigin:     func(r *http.Request) bool { return true },
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func checkPassword(cfg Config, provided string) bool {
	if provided == "" {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(cfg.Password), []byte(provided)) == 1
}

func tokenSigningKey(cfg Config) []byte {
	sec := cfg.TokenSecret
	if sec == "" {
		sec = cfg.Password
	}
	return []byte("myremote-ws-token:" + sec)
}

// Short-lived HMAC token so WebSocket URLs do not leak the master password into proxy logs
func issueWSToken(cfg Config, ttl time.Duration) (string, int64) {
	exp := time.Now().Add(ttl).Unix()
	expStr := strconv.FormatInt(exp, 10)
	mac := hmac.New(sha256.New, tokenSigningKey(cfg))
	mac.Write([]byte(expStr))
	sig := hex.EncodeToString(mac.Sum(nil))
	return expStr + "." + sig, exp
}

// Scoped HMAC token restricted strictly to a single paired device ID (used by public pairing & LAN mode)
func issueScopedWSToken(cfg Config, deviceID string, ttl time.Duration) (string, int64) {
	exp := time.Now().Add(ttl).Unix()
	expStr := strconv.FormatInt(exp, 10)
	encodedID := base64.RawURLEncoding.EncodeToString([]byte(deviceID))
	mac := hmac.New(sha256.New, tokenSigningKey(cfg))
	mac.Write([]byte(expStr + ":dev:" + encodedID))
	sig := hex.EncodeToString(mac.Sum(nil))
	return expStr + "." + encodedID + "." + sig, exp
}

// verifyAnyWSToken returns (valid, scopedDeviceID). Empty scopedDeviceID means legacy global token.
func verifyAnyWSToken(cfg Config, token string) (bool, string) {
	parts := strings.Split(token, ".")
	if len(parts) == 2 {
		exp, err := strconv.ParseInt(parts[0], 10, 64)
		if err != nil || time.Now().Unix() > exp {
			return false, ""
		}
		mac := hmac.New(sha256.New, tokenSigningKey(cfg))
		mac.Write([]byte(parts[0]))
		expected := hex.EncodeToString(mac.Sum(nil))
		return subtle.ConstantTimeCompare([]byte(expected), []byte(parts[1])) == 1, ""
	}
	if len(parts) == 3 {
		exp, err := strconv.ParseInt(parts[0], 10, 64)
		if err != nil || time.Now().Unix() > exp {
			return false, ""
		}
		mac := hmac.New(sha256.New, tokenSigningKey(cfg))
		mac.Write([]byte(parts[0] + ":dev:" + parts[1]))
		expected := hex.EncodeToString(mac.Sum(nil))
		if subtle.ConstantTimeCompare([]byte(expected), []byte(parts[2])) != 1 {
			return false, ""
		}
		rawID, err := base64.RawURLEncoding.DecodeString(parts[1])
		if err != nil || len(rawID) == 0 {
			return false, ""
		}
		return true, string(rawID)
	}
	return false, ""
}

// authorizeRequestEx returns (authorized, scopedDeviceID)
func authorizeRequestEx(cfg Config, r *http.Request) (bool, string) {
	if token := r.Header.Get("X-Remote-Token"); token != "" {
		if ok, scope := verifyAnyWSToken(cfg, token); ok {
			return true, scope
		}
	}
	if token := r.URL.Query().Get("token"); token != "" {
		if ok, scope := verifyAnyWSToken(cfg, token); ok {
			return true, scope
		}
	}
	if pass := r.Header.Get("X-Remote-Pass"); pass != "" && checkPassword(cfg, pass) {
		return true, ""
	}
	if pass := r.URL.Query().Get("pass"); pass != "" && checkPassword(cfg, pass) {
		return true, ""
	}
	return false, ""
}

func normalizeDeviceCode(raw string) string {
	var b strings.Builder
	for _, r := range strings.TrimSpace(raw) {
		if r == ' ' || r == '-' {
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}

func isValidSHA256Hex(s string) bool {
	if len(s) != 64 {
		return false
	}
	_, err := hex.DecodeString(s)
	return err == nil
}

func computePairPassHash(deviceID, pairPass string) string {
	sum := sha256.Sum256([]byte(deviceID + ":" + pairPass))
	return hex.EncodeToString(sum[:])
}

type ICEServer struct {
	URLs       []string `json:"urls"`
	Username   string   `json:"username,omitempty"`
	Credential string   `json:"credential,omitempty"`
}

func buildPublicSTUNConfig() ([]ICEServer, int64) {
	expiry := time.Now().Add(24 * time.Hour).Unix()
	return []ICEServer{
		{
			URLs: []string{
				"stun:stun.miwifi.com:3478",
				"stun:stun.qq.com:3478",
				"stun:stun.cloudflare.com:3478",
				"stun:stun.l.google.com:19302",
			},
		},
	}, expiry
}

func buildICEConfig(cfg Config, clientID string) ([]ICEServer, int64) {
	var servers []ICEServer
	expiry := time.Now().Add(24 * time.Hour).Unix()
	if cfg.TurnHost != "" {
		port := cfg.TurnPort
		if port == "" {
			port = "3478"
		}
		servers = append(servers, ICEServer{
			URLs: []string{
				fmt.Sprintf("stun:%s:%s", cfg.TurnHost, port),
				"stun:stun.qq.com:3478",
			},
		})
		if cfg.TurnSecret != "" {
			username := fmt.Sprintf("%d:%s", expiry, clientID)
			mac := hmac.New(sha1.New, []byte(cfg.TurnSecret))
			mac.Write([]byte(username))
			credential := base64.StdEncoding.EncodeToString(mac.Sum(nil))
			servers = append(servers, ICEServer{
				URLs: []string{
					fmt.Sprintf("turn:%s:%s?transport=udp", cfg.TurnHost, port),
					fmt.Sprintf("turn:%s:%s?transport=tcp", cfg.TurnHost, port),
				},
				Username:   username,
				Credential: credential,
			})
		}
	} else {
		return buildPublicSTUNConfig()
	}
	return servers, expiry
}

func buildServerHandler(cfg Config, hub *Hub, limiter *authLimiter) http.Handler {
	mux := http.NewServeMux()

	mux.HandleFunc("/api/health", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":                   true,
			"public_pairing":       cfg.AllowPublicPairing,
			"version":              "2.1.0",
		})
	})

	// Zero-config public / device-code pairing authentication (isolated per device ID, P2P STUN only)
	mux.HandleFunc("/api/pair/auth", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		if !cfg.AllowPublicPairing {
			http.Error(w, "public pairing disabled", http.StatusForbidden)
			return
		}
		ip := clientIP(r)
		if limiter.isBlocked(ip) {
			http.Error(w, "too many attempts, try again later", http.StatusTooManyRequests)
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
		devID := normalizeDeviceCode(body.DeviceID)
		if devID == "" || strings.TrimSpace(body.Password) == "" {
			http.Error(w, "missing device_id or password", http.StatusBadRequest)
			return
		}
		agent := hub.getAgent(devID)
		if agent == nil || agent.pairPassHash == "" {
			limiter.recordFail(ip)
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusNotFound)
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": "device_offline"})
			return
		}
		providedHash := computePairPassHash(devID, strings.TrimSpace(body.Password))
		if subtle.ConstantTimeCompare([]byte(agent.pairPassHash), []byte(providedHash)) != 1 {
			limiter.recordFail(ip)
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusUnauthorized)
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": "invalid_password"})
			return
		}
		iceServers, iceExp := buildPublicSTUNConfig()
		wsToken, wsTokenExp := issueScopedWSToken(cfg, devID, 12*time.Hour)
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":                  true,
			"device_id":           devID,
			"device":              agent.info,
			"ice_servers":         iceServers,
			"ice_expires_at":      iceExp,
			"ws_token":            wsToken,
			"ws_token_expires_at": wsTokenExp,
			"public_pair":         true,
		})
	})

	mux.HandleFunc("/api/auth", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		ip := clientIP(r)
		if limiter.isBlocked(ip) {
			http.Error(w, "too many attempts, try again later", http.StatusTooManyRequests)
			return
		}
		var body struct {
			Password string `json:"password"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&body); err != nil {
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}
		if !checkPassword(cfg, body.Password) {
			limiter.recordFail(ip)
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		iceServers, iceExp := buildICEConfig(cfg, "web")
		wsToken, wsTokenExp := issueWSToken(cfg, 12*time.Hour)
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":                  true,
			"ice_servers":         iceServers,
			"ice_expires_at":      iceExp,
			"ws_token":            wsToken,
			"ws_token_expires_at": wsTokenExp,
		})
	})

	mux.HandleFunc("/api/ice", func(w http.ResponseWriter, r *http.Request) {
		ip := clientIP(r)
		if limiter.isBlocked(ip) {
			http.Error(w, "too many attempts", http.StatusTooManyRequests)
			return
		}
		// Public pairing agent ICE bootstrap (P2P STUN only, no owner TURN secret exposed)
		if r.URL.Query().Get("public") == "1" {
			if !cfg.AllowPublicPairing {
				http.Error(w, "public pairing disabled", http.StatusForbidden)
				return
			}
			pairHash := strings.ToLower(strings.TrimSpace(r.Header.Get("X-Pair-Pass-Hash")))
			if !isValidSHA256Hex(pairHash) {
				http.Error(w, "invalid pair hash", http.StatusBadRequest)
				return
			}
			iceServers, iceExp := buildPublicSTUNConfig()
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("Cache-Control", "no-store")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ice_servers":    iceServers,
				"ice_expires_at": iceExp,
				"public_pair":    true,
			})
			return
		}

		authed, scopedDevID := authorizeRequestEx(cfg, r)
		if !authed {
			limiter.recordFail(ip)
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		clientID := r.URL.Query().Get("id")
		if clientID == "" {
			clientID = "client"
		}
		var iceServers []ICEServer
		var iceExp int64
		var wsToken string
		var wsTokenExp int64
		if scopedDevID != "" {
			iceServers, iceExp = buildPublicSTUNConfig()
			wsToken, wsTokenExp = issueScopedWSToken(cfg, scopedDevID, 12*time.Hour)
		} else {
			iceServers, iceExp = buildICEConfig(cfg, clientID)
			wsToken, wsTokenExp = issueWSToken(cfg, 12*time.Hour)
		}
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ice_servers":         iceServers,
			"ice_expires_at":      iceExp,
			"ws_token":            wsToken,
			"ws_token_expires_at": wsTokenExp,
		})
	})

	mux.HandleFunc("/ws", func(w http.ResponseWriter, r *http.Request) {
		ip := clientIP(r)
		if limiter.isBlocked(ip) {
			http.Error(w, "too many attempts", http.StatusTooManyRequests)
			return
		}
		q := r.URL.Query()
		role := q.Get("role")
		if role != "agent" && role != "controller" {
			http.Error(w, "invalid role", http.StatusBadRequest)
			return
		}

		authed, scopedDevID := authorizeRequestEx(cfg, r)
		isPublicAgent := false
		pairPassHash := strings.ToLower(strings.TrimSpace(r.Header.Get("X-Pair-Pass-Hash")))
		if pairPassHash == "" {
			pairPassHash = strings.ToLower(strings.TrimSpace(q.Get("pair_hash")))
		}
		if pairPassHash != "" && !isValidSHA256Hex(pairPassHash) {
			pairPassHash = ""
		}

		if !authed {
			// Allow public device-code agent registration when public pairing is enabled
			if role == "agent" && q.Get("public") == "1" && cfg.AllowPublicPairing && pairPassHash != "" {
				isPublicAgent = true
			} else {
				limiter.recordFail(ip)
				http.Error(w, "unauthorized", http.StatusUnauthorized)
				return
			}
		} else if role == "agent" && scopedDevID != "" {
			// Scoped controller tokens cannot register as agents
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}

		id := normalizeDeviceCode(q.Get("id"))
		if id == "" {
			if isPublicAgent {
				http.Error(w, "missing device id", http.StatusBadRequest)
				return
			}
			id = fmt.Sprintf("%s-%d", role, time.Now().UnixNano())
		}
		name := q.Get("name")
		if name == "" {
			name = id
		}

		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			log.Printf("[ws] upgrade error: %v", err)
			return
		}

		client := &Client{
			id:              id,
			role:            role,
			isPublic:        isPublicAgent || scopedDevID != "",
			pairPassHash:    pairPassHash,
			allowedDeviceID: scopedDevID,
			info: DeviceInfo{
				ID:          id,
				Name:        name,
				OS:          envOr("OS_HINT", q.Get("os")),
				ConnectedAt: time.Now().Unix(),
			},
			conn:    conn,
			sendCh:  make(chan []byte, 128),
			probeCh: make(chan struct{}, 1),
			done:    make(chan struct{}),
		}
		client.touch()
		if err := hub.register(client); err != nil {
			errPayload, _ := json.Marshal(map[string]string{"error": err.Error()})
			errMsg, _ := json.Marshal(SignalMessage{Type: "error", Payload: errPayload})
			_ = conn.WriteMessage(websocket.TextMessage, errMsg)
			_ = conn.Close()
			return
		}

		pingInterval := 15 * time.Second
		readTimeout := 45 * time.Second
		writeTimeout := 10 * time.Second
		if role == "agent" {
			pingInterval = 8 * time.Second
			readTimeout = 25 * time.Second
			writeTimeout = 8 * time.Second
		}

		// Write pump (sole writer to conn; never calls SetReadDeadline to avoid data race with read pump)
		go func() {
			ticker := time.NewTicker(pingInterval)
			defer func() {
				ticker.Stop()
				client.close()
				_ = conn.Close()
			}()
			for {
				select {
				case <-client.done:
					_ = conn.SetWriteDeadline(time.Now().Add(2 * time.Second))
					_ = conn.WriteMessage(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""))
					return
				case data := <-client.sendCh:
					_ = conn.SetWriteDeadline(time.Now().Add(writeTimeout))
					if err := conn.WriteMessage(websocket.TextMessage, data); err != nil {
						return
					}
				case <-client.probeCh:
					probeSentAt := time.Now().UnixNano()
					_ = conn.SetWriteDeadline(time.Now().Add(4 * time.Second))
					if err := conn.WriteMessage(websocket.PingMessage, nil); err != nil {
						return
					}
					go func(sentAt int64) {
						select {
						case <-time.After(5 * time.Second):
							if client.lastActivity.Load() < sentAt {
								log.Printf("[hub] agent %s failed 5s liveness probe -> evicting stale connection", client.id)
								client.close()
							}
						case <-client.done:
						}
					}(probeSentAt)
				case <-ticker.C:
					_ = conn.SetWriteDeadline(time.Now().Add(writeTimeout))
					if err := conn.WriteMessage(websocket.PingMessage, nil); err != nil {
						return
					}
				}
			}
		}()

		// Send initial device list to controller & immediately probe relevant agents for freshness
		if role == "controller" {
			client.send(hub.deviceListJSONFor(client))
			hub.probeAgentsFor(client)
		}

		// Read pump
		conn.SetReadLimit(512 * 1024)
		_ = conn.SetReadDeadline(time.Now().Add(readTimeout))
		conn.SetPongHandler(func(string) error {
			client.touch()
			_ = conn.SetReadDeadline(time.Now().Add(readTimeout))
			return nil
		})

		defer func() {
			hub.unregister(client)
			client.close()
		}()

		for {
			_, raw, err := conn.ReadMessage()
			if err != nil {
				break
			}
			client.touch()
			_ = conn.SetReadDeadline(time.Now().Add(readTimeout))
			var msg SignalMessage
			if err := json.Unmarshal(raw, &msg); err != nil {
				continue
			}
			if msg.Type == "ping" {
				client.send([]byte(`{"type":"pong"}`))
				continue
			}
			if msg.Type == "agent_meta" && client.role == "agent" {
				var meta struct {
					Width    int    `json:"width"`
					Height   int    `json:"height"`
					Name     string `json:"name"`
					Version  string `json:"version"`
					Battery  *int   `json:"battery"`
					Charging *bool  `json:"charging"`
				}
				if json.Unmarshal(msg.Payload, &meta) == nil {
					hub.mu.Lock()
					if meta.Width > 0 {
						client.info.Width = meta.Width
					}
					if meta.Height > 0 {
						client.info.Height = meta.Height
					}
					if meta.Name != "" {
						client.info.Name = meta.Name
					}
					if meta.Version != "" {
						client.info.Version = meta.Version
					}
					if meta.Battery != nil {
						client.info.Battery = *meta.Battery
					}
					if meta.Charging != nil {
						client.info.Charging = *meta.Charging
					}
					hub.mu.Unlock()
					hub.broadcastDevicesForAgent(client.id, client.isPublic)
				}
				continue
			}
			if msg.TargetID != "" {
				hub.route(client, msg)
			}
		}
	})

	// Public Release Download Counter (atomic write + per-IP cooldown anti-spam)
	var dlMu sync.Mutex
	dlRecent := make(map[string]time.Time)
	dlStatsPath := filepath.Join(filepath.Dir(cfg.WebDir), "release_stats.json")
	type dlStats struct {
		Arm64 int `json:"arm64"`
		X8664 int `json:"x86_64"`
	}
	loadDLStats := func() dlStats {
		var s dlStats
		if raw, err := os.ReadFile(dlStatsPath); err == nil {
			_ = json.Unmarshal(raw, &s)
		}
		return s
	}
	saveDLStatsAtomic := func(s dlStats) {
		raw, err := json.Marshal(s)
		if err != nil {
			return
		}
		tmp := dlStatsPath + ".tmp"
		if err := os.WriteFile(tmp, raw, 0644); err == nil {
			_ = os.Rename(tmp, dlStatsPath)
		}
	}
	writeDLResp := func(w http.ResponseWriter, s dlStats) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		_ = json.NewEncoder(w).Encode(map[string]int{
			"total":  s.Arm64 + s.X8664,
			"arm64":  s.Arm64,
			"x86_64": s.X8664,
		})
	}
	mux.HandleFunc("/api/release/stats", func(w http.ResponseWriter, r *http.Request) {
		dlMu.Lock()
		s := loadDLStats()
		dlMu.Unlock()
		writeDLResp(w, s)
	})
	mux.HandleFunc("/api/release/hit", func(w http.ResponseWriter, r *http.Request) {
		arch := r.URL.Query().Get("arch")
		ip := clientIP(r)
		dlMu.Lock()
		s := loadDLStats()
		now := time.Now()
		if last, ok := dlRecent[ip]; !ok || now.Sub(last) > 10*time.Second {
			dlRecent[ip] = now
			if arch == "x86_64" {
				s.X8664++
			} else {
				s.Arm64++
			}
			saveDLStatsAtomic(s)
			if len(dlRecent) > 2048 {
				for k, v := range dlRecent {
					if now.Sub(v) > time.Minute {
						delete(dlRecent, k)
					}
				}
			}
		}
		dlMu.Unlock()
		writeDLResp(w, s)
	})

	absWeb, _ := filepath.Abs(cfg.WebDir)
	fileSrv := http.FileServer(http.Dir(absWeb))
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/" || strings.HasSuffix(r.URL.Path, ".html") {
			w.Header().Set("Cache-Control", "no-cache")
		}
		fileSrv.ServeHTTP(w, r)
	})
	return mux
}

func main() {
	allowPub := strings.ToLower(envOr("ALLOW_PUBLIC_PAIRING", "true"))
	cfg := Config{
		ListenAddr:         envOr("LISTEN_ADDR", ":9765"),
		Password:           envOr("REMOTE_PASS", "change-me-please"),
		TokenSecret:        envOr("TOKEN_SECRET", ""),
		TurnHost:           envOr("TURN_HOST", ""),
		TurnPort:           envOr("TURN_PORT", "3478"),
		TurnSecret:         envOr("TURN_SECRET", ""),
		WebDir:             envOr("WEB_DIR", "../web"),
		AllowPublicPairing: allowPub != "false" && allowPub != "0" && allowPub != "no",
	}

	hub := newHub()
	limiter := newAuthLimiter()
	handler := buildServerHandler(cfg, hub, limiter)

	absWeb, _ := filepath.Abs(cfg.WebDir)
	log.Printf("[server] listening on %s | webDir=%s | turn=%s:%s | publicPairing=%v", cfg.ListenAddr, absWeb, cfg.TurnHost, cfg.TurnPort, cfg.AllowPublicPairing)

	srv := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           handler,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	// Graceful shutdown on SIGTERM / SIGINT
	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		sig := <-sigCh
		log.Printf("[server] received %v, shutting down gracefully...", sig)
		hub.closeAll()
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = srv.Shutdown(ctx)
	}()

	if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatal(err)
	}
}
