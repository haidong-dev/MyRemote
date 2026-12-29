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
	ListenAddr string
	Password   string
	TurnHost   string
	TurnPort   string
	TurnSecret string
	WebDir     string
}

type SignalMessage struct {
	Type       string          `json:"type"`
	TargetID   string          `json:"target_id,omitempty"`
	FromID     string          `json:"from_id,omitempty"`
	Session    string          `json:"session_id,omitempty"`
	Portrait   bool            `json:"portrait,omitempty"`
	Codec      string          `json:"codec,omitempty"`
	IceRestart bool            `json:"ice_restart,omitempty"`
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
	id         string
	role       string // "agent" or "controller"
	info       DeviceInfo
	conn       *websocket.Conn
	sendCh     chan []byte
	probeCh    chan struct{}
	lastActivity atomic.Int64
	done       chan struct{}
	closeOnce  sync.Once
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

func (h *Hub) register(c *Client) {
	var replaced *Client
	h.mu.Lock()
	if c.role == "agent" {
		if old, ok := h.agents[c.id]; ok {
			replaced = old
		}
		h.agents[c.id] = c
		log.Printf("[hub] agent online: id=%s name=%s", c.id, c.info.Name)
	} else {
		if old, ok := h.controllers[c.id]; ok {
			replaced = old
		}
		h.controllers[c.id] = c
		log.Printf("[hub] controller online: id=%s", c.id)
	}
	h.mu.Unlock()
	if replaced != nil {
		replaced.close()
	}
	if c.role == "agent" {
		h.broadcastDevices()
	}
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
		h.broadcastDevices()
	}
}

func (h *Hub) deviceListJSON() []byte {
	h.mu.RLock()
	list := make([]DeviceInfo, 0, len(h.agents))
	for _, a := range h.agents {
		list = append(list, a.info)
	}
	h.mu.RUnlock()
	payload, _ := json.Marshal(list)
	msg, _ := json.Marshal(SignalMessage{
		Type:    "devices",
		Payload: payload,
	})
	return msg
}

func (h *Hub) broadcastDevices() {
	data := h.deviceListJSON()
	h.mu.RLock()
	ctrls := make([]*Client, 0, len(h.controllers))
	for _, ctrl := range h.controllers {
		ctrls = append(ctrls, ctrl)
	}
	h.mu.RUnlock()
	for _, ctrl := range ctrls {
		ctrl.send(data)
	}
}

func (h *Hub) probeAgents() {
	h.mu.RLock()
	agents := make([]*Client, 0, len(h.agents))
	for _, a := range h.agents {
		agents = append(agents, a)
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
		target = h.agents[msg.TargetID]
	} else {
		target = h.controllers[msg.TargetID]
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

// Short-lived HMAC token so WebSocket URLs do not leak the master password into proxy logs
func issueWSToken(cfg Config, ttl time.Duration) (string, int64) {
	exp := time.Now().Add(ttl).Unix()
	expStr := strconv.FormatInt(exp, 10)
	mac := hmac.New(sha256.New, []byte("myremote-ws-token:"+cfg.Password))
	mac.Write([]byte(expStr))
	sig := hex.EncodeToString(mac.Sum(nil))
	return expStr + "." + sig, exp
}

func verifyWSToken(cfg Config, token string) bool {
	parts := strings.SplitN(token, ".", 2)
	if len(parts) != 2 {
		return false
	}
	exp, err := strconv.ParseInt(parts[0], 10, 64)
	if err != nil || time.Now().Unix() > exp {
		return false
	}
	mac := hmac.New(sha256.New, []byte("myremote-ws-token:"+cfg.Password))
	mac.Write([]byte(parts[0]))
	expected := hex.EncodeToString(mac.Sum(nil))
	return subtle.ConstantTimeCompare([]byte(expected), []byte(parts[1])) == 1
}

func authorizeRequest(cfg Config, r *http.Request) bool {
	if token := r.Header.Get("X-Remote-Token"); token != "" && verifyWSToken(cfg, token) {
		return true
	}
	if token := r.URL.Query().Get("token"); token != "" && verifyWSToken(cfg, token) {
		return true
	}
	if pass := r.Header.Get("X-Remote-Pass"); pass != "" && checkPassword(cfg, pass) {
		return true
	}
	if pass := r.URL.Query().Get("pass"); pass != "" && checkPassword(cfg, pass) {
		return true
	}
	return false
}

type ICEServer struct {
	URLs       []string `json:"urls"`
	Username   string   `json:"username,omitempty"`
	Credential string   `json:"credential,omitempty"`
}

func buildICEConfig(cfg Config, clientID string) ([]ICEServer, int64) {
	var servers []ICEServer
	expiry := time.Now().Add(24 * time.Hour).Unix()
	if cfg.TurnHost != "" {
		port := cfg.TurnPort
		if port == "" {
			port = "3478"
		}
		// Put self-hosted low-latency Shanghai STUN first + 1 domestic fallback STUN to keep ICE gathering fast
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
		servers = append(servers, ICEServer{
			URLs: []string{
				"stun:stun.miwifi.com:3478",
				"stun:stun.qq.com:3478",
			},
		})
	}
	return servers, expiry
}

func main() {
	cfg := Config{
		ListenAddr: envOr("LISTEN_ADDR", ":9765"),
		Password:   envOr("REMOTE_PASS", "change-me-please"),
		TurnHost:   envOr("TURN_HOST", ""),
		TurnPort:   envOr("TURN_PORT", "3478"),
		TurnSecret: envOr("TURN_SECRET", ""),
		WebDir:     envOr("WEB_DIR", "../web"),
	}

	hub := newHub()
	limiter := newAuthLimiter()
	mux := http.NewServeMux()

	mux.HandleFunc("/api/health", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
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
		if !authorizeRequest(cfg, r) {
			limiter.recordFail(ip)
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		clientID := r.URL.Query().Get("id")
		if clientID == "" {
			clientID = "client"
		}
		iceServers, iceExp := buildICEConfig(cfg, clientID)
		wsToken, wsTokenExp := issueWSToken(cfg, 12*time.Hour)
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
		if !authorizeRequest(cfg, r) {
			limiter.recordFail(ip)
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		q := r.URL.Query()
		role := q.Get("role")
		if role != "agent" && role != "controller" {
			http.Error(w, "invalid role", http.StatusBadRequest)
			return
		}
		id := q.Get("id")
		if id == "" {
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
			id:   id,
			role: role,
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
		hub.register(client)

		pingInterval := 15 * time.Second
		readTimeout := 45 * time.Second
		writeTimeout := 10 * time.Second
		if role == "agent" {
			// Tolerate brief cellular/relay jitter without dropping online presence while still catching dead Macs within 25s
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
					// Immediate liveness ping triggered when a controller connects; evict sleeping/dead Macs within 5s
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

		// Send initial device list to controller & immediately probe agents for freshness
		if role == "controller" {
			client.send(hub.deviceListJSON())
			hub.probeAgents()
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
					hub.broadcastDevices()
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
	log.Printf("[server] listening on %s | webDir=%s | turn=%s:%s", cfg.ListenAddr, absWeb, cfg.TurnHost, cfg.TurnPort)
	fileSrv := http.FileServer(http.Dir(absWeb))
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/" || strings.HasSuffix(r.URL.Path, ".html") {
			w.Header().Set("Cache-Control", "no-cache")
		}
		fileSrv.ServeHTTP(w, r)
	})

	srv := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           mux,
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
