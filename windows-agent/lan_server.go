package main

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"github.com/pion/webrtc/v4"
	qrcode "github.com/skip2/go-qrcode"
)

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

func isLoopbackRequest(r *http.Request) bool {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	ip := net.ParseIP(strings.Trim(host, "[]"))
	return ip != nil && ip.IsLoopback()
}

func locateWebDir(flagWebDir string) string {
	candidates := []string{}
	if strings.TrimSpace(flagWebDir) != "" {
		candidates = append(candidates, flagWebDir)
	}
	if exe, err := os.Executable(); err == nil {
		dir := filepath.Dir(exe)
		candidates = append(candidates,
			filepath.Join(dir, "web"),
			filepath.Join(dir, "..", "web"),
		)
	}
	candidates = append(candidates, "web", filepath.Join("..", "web"))
	for _, c := range candidates {
		if st, err := os.Stat(filepath.Join(c, "index.html")); err == nil && !st.IsDir() {
			return c
		}
	}
	return ""
}

func buildPairingURI(cfg HostConfig, lanIP string, lanPort int) string {
	q := url.Values{}
	q.Set("id", cfg.DeviceID)
	q.Set("pass", cfg.PairPassword)
	q.Set("name", cfg.DeviceName)
	if lanIP != "" && lanIP != "127.0.0.1" && lanPort > 0 {
		q.Set("lan", fmt.Sprintf("http://%s:%d", lanIP, lanPort))
	}
	if srv := strings.TrimSpace(cfg.SignalServer); srv != "" {
		q.Set("server", srv)
	}
	return "myremote://pair?" + q.Encode()
}

// buildLANSignalingHandler exposes:
// 1. /api/health, /api/auth (for Web client), /api/pair/auth (for iOS/Mac QR pairing), /api/ice, /ws
// 2. / (serves web/ client directly so another Windows PC can control via Chrome/Edge with zero install!)
// 3. /pair & /api/local/* (loopback-only local pairing QR & settings dashboard)
func buildLANSignalingHandler(
	getCfg func() HostConfig,
	onUpdateCfg func(HostConfig) error,
	getLANInfo func() (string, int),
	getCloudOnline func() bool,
	webDir string,
	holder *SessionHolder,
) http.Handler {
	tokenSecret := make([]byte, 32)
	_, _ = rand.Read(tokenSecret)
	limiter := &lanAuthLimiter{buckets: make(map[string][]time.Time)}

	issueToken := func(devID string) (string, int64) {
		exp := time.Now().Add(24 * time.Hour).Unix()
		msg := fmt.Sprintf("lan:%s:%d", devID, exp)
		mac := hmac.New(sha256.New, tokenSecret)
		mac.Write([]byte(msg))
		sig := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
		return fmt.Sprintf("%d.%s", exp, sig), exp
	}

	verifyToken := func(tok, devID string) bool {
		parts := strings.SplitN(tok, ".", 2)
		if len(parts) != 2 {
			return false
		}
		exp, err := strconv.ParseInt(parts[0], 10, 64)
		if err != nil || time.Now().Unix() > exp {
			return false
		}
		msg := fmt.Sprintf("lan:%s:%d", devID, exp)
		mac := hmac.New(sha256.New, tokenSecret)
		mac.Write([]byte(msg))
		expected := base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
		return subtle.ConstantTimeCompare([]byte(parts[1]), []byte(expected)) == 1
	}

	checkPass := func(got, want string) bool {
		if want == "" {
			return false
		}
		return subtle.ConstantTimeCompare([]byte(strings.TrimSpace(got)), []byte(strings.TrimSpace(want))) == 1
	}

	upgrader := websocket.Upgrader{
		CheckOrigin:     func(r *http.Request) bool { return true },
		ReadBufferSize:  65536,
		WriteBufferSize: 65536,
	}

	mux := http.NewServeMux()

	mux.HandleFunc("/api/health", func(w http.ResponseWriter, r *http.Request) {
		cfg := getCfg()
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":          true,
			"mode":        "lan_direct",
			"os":          "windows",
			"device_id":   cfg.DeviceID,
			"device_name": cfg.DeviceName,
			"version":     agentVersion,
		})
	})

	// Web client authentication endpoint (/api/auth -> compatible with web/app.js)
	mux.HandleFunc("/api/auth", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		ip, _, _ := net.SplitHostPort(r.RemoteAddr)
		if limiter.isBlocked(ip) {
			http.Error(w, "too many attempts", http.StatusTooManyRequests)
			return
		}
		var req struct {
			Password string `json:"password"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}
		cfg := getCfg()
		if !checkPass(req.Password, cfg.PairPassword) {
			limiter.recordFail(ip)
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		tok, exp := issueToken(cfg.DeviceID)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(ICEResponse{
			ICEServers:       []webrtc.ICEServer{{URLs: []string{"stun:stun.l.google.com:19302"}}},
			ICEExpiresAt:     exp,
			WSToken:          tok,
			WSTokenExpiresAt: exp,
		})
	})

	// Mobile / Desktop QR pairing authentication endpoint (/api/pair/auth)
	mux.HandleFunc("/api/pair/auth", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		ip, _, _ := net.SplitHostPort(r.RemoteAddr)
		if limiter.isBlocked(ip) {
			http.Error(w, "too many attempts", http.StatusTooManyRequests)
			return
		}
		var req struct {
			DeviceID string `json:"device_id"`
			Password string `json:"password"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}
		cfg := getCfg()
		cleanID := strings.ReplaceAll(strings.ReplaceAll(strings.TrimSpace(req.DeviceID), " ", ""), "-", "")
		if (cleanID != "" && cleanID != cfg.DeviceID) || !checkPass(req.Password, cfg.PairPassword) {
			limiter.recordFail(ip)
			http.Error(w, "invalid device code or password", http.StatusUnauthorized)
			return
		}
		tok, exp := issueToken(cfg.DeviceID)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ice_servers":         []webrtc.ICEServer{{URLs: []string{"stun:stun.l.google.com:19302"}}},
			"ice_expires_at":      exp,
			"ws_token":            tok,
			"ws_token_expires_at": exp,
			"device_id":           cfg.DeviceID,
			"device_name":         cfg.DeviceName,
		})
	})

	mux.HandleFunc("/api/ice", func(w http.ResponseWriter, r *http.Request) {
		cfg := getCfg()
		tok := r.Header.Get("X-Remote-Token")
		pass := r.Header.Get("X-Remote-Pass")
		if tok == "" {
			tok = r.URL.Query().Get("token")
		}
		if pass == "" {
			pass = r.URL.Query().Get("pass")
		}
		if !(verifyToken(tok, cfg.DeviceID) || checkPass(pass, cfg.PairPassword)) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		newTok, exp := issueToken(cfg.DeviceID)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(ICEResponse{
			ICEServers:       []webrtc.ICEServer{{URLs: []string{"stun:stun.l.google.com:19302"}}},
			ICEExpiresAt:     exp,
			WSToken:          newTok,
			WSTokenExpiresAt: exp,
		})
	})

	mux.HandleFunc("/ws", func(w http.ResponseWriter, r *http.Request) {
		cfg := getCfg()
		tok := r.URL.Query().Get("token")
		if tok == "" {
			tok = r.Header.Get("X-Remote-Token")
		}
		pass := r.URL.Query().Get("pass")
		if pass == "" {
			pass = r.Header.Get("X-Remote-Pass")
		}
		if !(verifyToken(tok, cfg.DeviceID) || checkPass(pass, cfg.PairPassword)) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}

		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer conn.Close()

		controllerID := strings.TrimSpace(r.URL.Query().Get("id"))
		if controllerID == "" {
			controllerID = fmt.Sprintf("lan-ctrl-%d", time.Now().UnixNano())
		}

		var writeMu sync.Mutex
		sendJSON := func(v any) {
			writeMu.Lock()
			defer writeMu.Unlock()
			_ = conn.SetWriteDeadline(time.Now().Add(8 * time.Second))
			_ = conn.WriteJSON(v)
		}

		// Immediately announce this Windows PC in the exact format expected by Web/iOS/Mac clients
		sendJSON(map[string]any{
			"type": "devices",
			"devices": []map[string]any{{
				"id":     cfg.DeviceID,
				"name":   cfg.DeviceName,
				"os":     "windows",
				"online": true,
			}},
		})

		ice := []webrtc.ICEServer{{URLs: []string{"stun:stun.l.google.com:19302"}}}
		sendSignal := func(m SignalMessage) {
			m.FromID = cfg.DeviceID
			sendJSON(m)
		}

		for {
			_, raw, err := conn.ReadMessage()
			if err != nil {
				holder.HandleDisconnect(controllerID)
				return
			}
			var msg SignalMessage
			if err := json.Unmarshal(raw, &msg); err != nil {
				continue
			}
			msg.FromID = controllerID
			switch msg.Type {
			case "ping":
				sendJSON(map[string]any{"type": "pong"})
			case "offer":
				holder.HandleOffer(msg, ice, sendSignal)
			case "candidate":
				holder.HandleCandidate(msg)
			case "disconnect":
				holder.HandleDisconnect(controllerID)
			}
		}
	})

	// Loopback-only local Pairing & Configuration endpoints
	mux.HandleFunc("/api/local/status", func(w http.ResponseWriter, r *http.Request) {
		if !isLoopbackRequest(r) {
			http.Error(w, "local access only", http.StatusForbidden)
			return
		}
		cfg := getCfg()
		lanIP, lanPort := getLANInfo()
		inSess, codec := holder.Status()
		enc := detectWindowsEncoder(cfg.Encoder)
		displays := enumerateDisplays(0)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"version":       agentVersion,
			"device_id":     cfg.DeviceID,
			"device_name":   cfg.DeviceName,
			"pair_password": cfg.PairPassword,
			"lan_ip":        lanIP,
			"lan_port":      lanPort,
			"web_url":       fmt.Sprintf("http://%s:%d/", lanIP, lanPort),
			"pair_uri":      buildPairingURI(cfg, lanIP, lanPort),
			"signal_server": cfg.SignalServer,
			"cloud_online":  getCloudOnline(),
			"in_session":    inSess,
			"codec":         codec,
			"encoder_info":  enc,
			"display_count": len(displays),
		})
	})

	mux.HandleFunc("/api/local/qr.png", func(w http.ResponseWriter, r *http.Request) {
		if !isLoopbackRequest(r) {
			http.Error(w, "local access only", http.StatusForbidden)
			return
		}
		cfg := getCfg()
		lanIP, lanPort := getLANInfo()
		uri := buildPairingURI(cfg, lanIP, lanPort)
		png, err := qrcode.Encode(uri, qrcode.Medium, 256)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "image/png")
		w.Header().Set("Cache-Control", "no-store")
		_, _ = w.Write(png)
	})

	mux.HandleFunc("/api/local/config", func(w http.ResponseWriter, r *http.Request) {
		if !isLoopbackRequest(r) {
			http.Error(w, "local access only", http.StatusForbidden)
			return
		}
		if r.Method != http.MethodPost {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			DeviceName     *string `json:"device_name"`
			SignalServer   *string `json:"signal_server"`
			ServerPassword *string `json:"server_password"`
			RegeneratePass bool    `json:"regenerate_pass"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8192)).Decode(&req); err != nil {
			http.Error(w, "bad json", http.StatusBadRequest)
			return
		}
		cfg := getCfg()
		if req.DeviceName != nil && strings.TrimSpace(*req.DeviceName) != "" {
			cfg.DeviceName = strings.TrimSpace(*req.DeviceName)
		}
		if req.SignalServer != nil {
			cfg.SignalServer = strings.TrimRight(strings.TrimSpace(*req.SignalServer), "/")
		}
		if req.ServerPassword != nil {
			cfg.ServerPassword = strings.TrimSpace(*req.ServerPassword)
		}
		if req.RegeneratePass {
			cfg.PairPassword = randomPairPassword(8)
		}
		if err := onUpdateCfg(cfg); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	mux.HandleFunc("/pair", func(w http.ResponseWriter, r *http.Request) {
		if !isLoopbackRequest(r) {
			http.Error(w, "local pairing dashboard only available on this PC (127.0.0.1)", http.StatusForbidden)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = w.Write([]byte(pairingDashboardHTML))
	})

	// Serve the MyRemote Web Client on / so another Windows PC opens http://<LAN_IP>:19765/ directly in Chrome/Edge!
	if webDir != "" {
		fs := http.FileServer(http.Dir(webDir))
		mux.Handle("/", fs)
		log.Printf("[lan] serving embedded Web client from %s", webDir)
	} else {
		mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
			if isLoopbackRequest(r) {
				http.Redirect(w, r, "/pair", http.StatusFound)
				return
			}
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			_, _ = w.Write([]byte("MyRemote Windows Host is running. Put the web/ folder next to MyRemoteHost.exe to enable direct browser control.\n"))
		})
	}

	return mux
}

const pairingDashboardHTML = `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>MyRemote Windows 被控端 · 配对与状态</title>
<style>
  :root { --bg:#f4f6fb; --card:#ffffff; --ink:#0f172a; --muted:#64748b; --accent:#2563eb; --ok:#16a34a; --warn:#ea580c; --line:rgba(15,23,42,.08); }
  * { box-sizing:border-box; }
  body { margin:0; font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","Microsoft YaHei",sans-serif; background:var(--bg); color:var(--ink); padding:28px 18px; }
  .wrap { max-width:780px; margin:0 auto; display:grid; gap:16px; }
  .header { display:flex; align-items:center; justify-content:space-between; gap:12px; }
  .brand { display:flex; align-items:center; gap:12px; }
  .logo { width:40px; height:40px; border-radius:12px; background:linear-gradient(135deg,#2563eb,#4f46e5); color:#fff; display:grid; place-items:center; font-weight:800; font-size:18px; }
  h1 { margin:0; font-size:20px; }
  .sub { color:var(--muted); font-size:12.5px; margin-top:2px; }
  .pill { padding:6px 12px; border-radius:999px; font-size:12px; font-weight:700; background:#e2e8f0; color:#334155; }
  .pill.ok { background:#dcfce7; color:#15803d; }
  .pill.warn { background:#ffedd5; color:#c2410c; }
  .card { background:var(--card); border:1px solid var(--line); border-radius:18px; padding:20px; box-shadow:0 10px 26px rgba(15,23,42,.05); }
  .grid { display:grid; grid-template-columns:230px 1fr; gap:20px; align-items:center; }
  @media (max-width:640px){ .grid { grid-template-columns:1fr; } }
  .qrbox { text-align:center; padding:12px; border-radius:16px; border:1px solid var(--line); background:#fafcff; }
  .qrbox img { width:196px; height:196px; display:block; margin:0 auto; border-radius:8px; }
  .kv { display:grid; gap:10px; }
  .row { display:flex; align-items:center; justify-content:space-between; gap:10px; padding:10px 12px; border-radius:12px; background:#f8fafc; border:1px solid var(--line); }
  .k { font-size:12px; color:var(--muted); }
  .v { font-family:ui-monospace,Consolas,monospace; font-size:15px; font-weight:700; word-break:break-all; }
  .btn { border:0; border-radius:10px; padding:8px 13px; font-size:12.5px; font-weight:700; cursor:pointer; background:var(--accent); color:#fff; }
  .btn.ghost { background:#e2e8f0; color:#0f172a; }
  .form { display:grid; gap:12px; margin-top:10px; }
  label { display:grid; gap:5px; font-size:12.5px; font-weight:600; color:#334155; }
  input { padding:10px 12px; border-radius:10px; border:1px solid #cbd5e1; font-size:14px; }
  .tip { font-size:12.5px; color:var(--muted); line-height:1.6; }
  .err { padding:12px 14px; border-radius:12px; background:#fef2f2; border:1px solid #fecaca; color:#b91c1c; font-size:13px; display:none; }
</style>
</head>
<body>
<div class="wrap">
  <div class="header">
    <div class="brand">
      <div class="logo">MR</div>
      <div>
        <h1>MyRemote Windows 被控端</h1>
        <div class="sub" id="subtitle">正在读取本机状态…</div>
      </div>
    </div>
    <div class="pill" id="statusPill">检测中</div>
  </div>

  <div class="err" id="ffmpegAlert"></div>

  <div class="card grid">
    <div class="qrbox">
      <img id="qrImg" src="/api/local/qr.png" alt="配对二维码" />
      <div class="sub" style="margin-top:8px;">iPhone 打开 MyRemote 扫一扫</div>
    </div>
    <div class="kv">
      <div class="row">
        <div><div class="k">本机 9 位设备码</div><div class="v" id="devId">—</div></div>
        <button class="btn ghost" onclick="copyText('devId')">复制</button>
      </div>
      <div class="row">
        <div><div class="k">配对密码（电脑浏览器 & 手机通用）</div><div class="v" id="pairPass">—</div></div>
        <div style="display:flex;gap:6px;">
          <button class="btn ghost" onclick="copyText('pairPass')">复制</button>
          <button class="btn ghost" onclick="regenPass()">换密码</button>
        </div>
      </div>
      <div class="row">
        <div><div class="k">另一台 Windows 电脑浏览器直连网址（免安装）</div><div class="v" id="webUrl">—</div></div>
        <button class="btn" onclick="copyText('webUrl')">复制网址</button>
      </div>
      <div class="tip">
        • <b>同 Wi-Fi / 局域网</b>：另一台 Windows 电脑直接用 Chrome / Edge 打开上方网址，输入配对密码即可 60fps 远程控制本机。<br/>
        • <b>iPhone 手机</b>：打开 MyRemote App 扫左侧二维码，或在浏览器打开上方网址添加到主屏幕。
      </div>
    </div>
  </div>

  <div class="card">
    <h2 style="margin:0 0 6px;font-size:16px;">跨网远程设置（家里连公司 / 手机 5G）</h2>
    <div class="tip">同局域网使用可留空；如需外网远程，填入你的 MyRemote 信令服务器地址（例如 <code>https://remote.example.com</code>）。</div>
    <div class="form">
      <label>电脑显示名称<input id="inName" placeholder="例如：公司 Windows 电脑" /></label>
      <label>信令服务器地址（可选）<input id="inServer" placeholder="https://remote.example.com" /></label>
      <label>自建服务器全局密码 REMOTE_PASS（可选；公共多租户信令请留空）<input id="inSrvPass" type="password" placeholder="留空则使用上方 9 位设备码独立隔离配对" /></label>
      <div style="display:flex;align-items:center;gap:10px;">
        <button class="btn" onclick="saveCfg()">保存并重连</button>
        <span class="sub" id="saveMsg"></span>
      </div>
    </div>
  </div>
</div>
<script>
let loaded = false;
async function refresh() {
  try {
    const r = await fetch('/api/local/status');
    const d = await r.json();
    document.getElementById('devId').textContent = d.device_id;
    document.getElementById('pairPass').textContent = d.pair_password;
    document.getElementById('webUrl').textContent = d.web_url;
    document.getElementById('subtitle').textContent =
      '版本 ' + d.version + ' · 屏幕数 ' + d.display_count + ' · 编码通道 ' + (d.encoder_info.message || '未就绪');
    const pill = document.getElementById('statusPill');
    if (d.in_session) {
      pill.className = 'pill ok';
      pill.textContent = '远程控制中 · ' + d.codec;
    } else if (d.cloud_online) {
      pill.className = 'pill ok';
      pill.textContent = '局域网 + 外网在线';
    } else {
      pill.className = 'pill ok';
      pill.textContent = '局域网直连就绪';
    }
    const alertBox = document.getElementById('ffmpegAlert');
    if (!d.encoder_info.ready) {
      alertBox.style.display = 'block';
      alertBox.textContent = '⚠️ ' + d.encoder_info.message;
    } else {
      alertBox.style.display = 'none';
    }
    if (!loaded) {
      document.getElementById('inName').value = d.device_name || '';
      document.getElementById('inServer').value = d.signal_server || '';
      loaded = true;
    }
  } catch (e) {}
}
function copyText(id) {
  const txt = document.getElementById(id).textContent;
  navigator.clipboard.writeText(txt);
}
async function regenPass() {
  await fetch('/api/local/config', { method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify({regenerate_pass:true}) });
  document.getElementById('qrImg').src = '/api/local/qr.png?t=' + Date.now();
  refresh();
}
async function saveCfg() {
  const body = {
    device_name: document.getElementById('inName').value.trim(),
    signal_server: document.getElementById('inServer').value.trim(),
    server_password: document.getElementById('inSrvPass').value.trim()
  };
  const r = await fetch('/api/local/config', { method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify(body) });
  document.getElementById('saveMsg').textContent = r.ok ? '已保存，正在生效…' : '保存失败';
  document.getElementById('qrImg').src = '/api/local/qr.png?t=' + Date.now();
  setTimeout(refresh, 400);
}
refresh();
setInterval(refresh, 3000);
</script>
</body>
</html>`
