package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/gorilla/websocket"
	"github.com/pion/webrtc/v4"
)

func main() {
	initPlatformDPI()

	flagServer := flag.String("server", "", "Optional cloud signaling server URL (e.g. https://remote.example.com)")
	flagPass := flag.String("pass", "", "Optional self-hosted REMOTE_PASS")
	flagName := flag.String("name", "", "Display name for this Windows PC")
	flagLANPort := flag.Int("lan-port", 0, "Local LAN signaling & Web client HTTP port (default 19765)")
	flagWebDir := flag.String("web-dir", "", "Path to MyRemote web/ static directory")
	flagEncoder := flag.String("encoder", "", "Preferred H.264 encoder: auto | nvenc | qsv | amf | x264")
	flagNoBrowser := flag.Bool("no-browser", false, "Do not auto-open the local pairing dashboard in browser")
	flag.Parse()

	cfg := loadOrCreateHostConfig()
	if strings.TrimSpace(*flagServer) != "" {
		cfg.SignalServer = strings.TrimRight(strings.TrimSpace(*flagServer), "/")
	}
	if strings.TrimSpace(*flagPass) != "" {
		cfg.ServerPassword = strings.TrimSpace(*flagPass)
	}
	if strings.TrimSpace(*flagName) != "" {
		cfg.DeviceName = strings.TrimSpace(*flagName)
	}
	if *flagLANPort > 0 {
		cfg.LANPort = *flagLANPort
	}
	if strings.TrimSpace(*flagEncoder) != "" {
		cfg.Encoder = strings.TrimSpace(*flagEncoder)
	}

	var (
		stateMu     sync.RWMutex
		currentCfg  = cfg
		cloudOnline atomic.Bool
		cloudReload = make(chan struct{}, 1)
	)

	getCfg := func() HostConfig {
		stateMu.RLock()
		defer stateMu.RUnlock()
		return currentCfg
	}

	onUpdateCfg := func(next HostConfig) error {
		if err := saveHostConfig(next); err != nil {
			return err
		}
		stateMu.Lock()
		currentCfg = next
		stateMu.Unlock()
		select {
		case cloudReload <- struct{}{}:
		default:
		}
		return nil
	}

	holder := newSessionHolder(cfg.Encoder, cfg.FPS)
	encInfo := detectWindowsEncoder(cfg.Encoder)
	if encInfo.Ready {
		log.Printf("[init] Windows capture ready: %s", encInfo.Message)
	} else {
		log.Printf("[init] WARNING: %s", encInfo.Message)
	}

	lanIP := detectPrimaryLANIPv4()
	lanPort := cfg.LANPort
	if lanPort <= 0 {
		lanPort = 19765
	}

	// Bind LAN HTTP+WS server (falls back to ephemeral port if 19765 is busy)
	ln, err := net.Listen("tcp", fmt.Sprintf(":%d", lanPort))
	if err != nil {
		ln, err = net.Listen("tcp", ":0")
		if err != nil {
			log.Fatalf("[lan] failed to listen: %v", err)
		}
	}
	actualPort := ln.Addr().(*net.TCPAddr).Port
	getLANInfo := func() (string, int) {
		return detectPrimaryLANIPv4(), actualPort
	}

	webDir := locateWebDir(*flagWebDir)
	handler := buildLANSignalingHandler(getCfg, onUpdateCfg, getLANInfo, cloudOnline.Load, webDir, holder)
	httpSrv := &http.Server{Handler: handler}
	go func() {
		if err := httpSrv.Serve(ln); err != nil && err != http.ErrServerClosed {
			log.Printf("[lan] http server error: %v", err)
		}
	}()

	pairURL := fmt.Sprintf("http://127.0.0.1:%d/pair", actualPort)
	lanWebURL := fmt.Sprintf("http://%s:%d/", lanIP, actualPort)

	fmt.Println("============================================================")
	fmt.Printf("  MyRemote Windows Host (%s)\n", agentVersion)
	fmt.Printf("  电脑名称: %s\n", cfg.DeviceName)
	fmt.Printf("  设备码  : %s\n", cfg.DeviceID)
	fmt.Printf("  配对密码: %s\n", cfg.PairPassword)
	fmt.Printf("  同Wi-Fi另一台电脑浏览器打开: %s\n", lanWebURL)
	fmt.Printf("  本机配对二维码与设置面板  : %s\n", pairURL)
	fmt.Println("============================================================")

	if !*flagNoBrowser {
		go func() {
			time.Sleep(350 * time.Millisecond)
			openURLInBrowser(pairURL)
		}()
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	// Optional Cloud Signaling Connector (supports both legacy REMOTE_PASS and v2.1 multi-tenant pair_pass_hash!)
	go runCloudSignalingLoop(ctx, getCfg, cloudReload, &cloudOnline, holder)

	<-ctx.Done()
	log.Printf("[shutdown] closing MyRemote Windows Host...")
	holder.CloseAll()
	shutCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_ = httpSrv.Shutdown(shutCtx)
}

func runCloudSignalingLoop(
	ctx context.Context,
	getCfg func() HostConfig,
	reloadCh <-chan struct{},
	cloudOnline *atomic.Bool,
	holder *SessionHolder,
) {
	for {
		cfg := getCfg()
		srv := strings.TrimRight(strings.TrimSpace(cfg.SignalServer), "/")
		if srv == "" {
			cloudOnline.Store(false)
			select {
			case <-ctx.Done():
				return
			case <-reloadCh:
				continue
			case <-time.After(5 * time.Second):
				continue
			}
		}

		connCtx, cancelConn := context.WithCancel(ctx)
		go func() {
			select {
			case <-reloadCh:
				cancelConn()
			case <-connCtx.Done():
			}
		}()

		err := connectCloudOnce(connCtx, cfg, cloudOnline, holder)
		cancelConn()
		cloudOnline.Store(false)
		if ctx.Err() != nil {
			return
		}
		if err != nil {
			log.Printf("[cloud] disconnected from %s: %v (retrying in 4s)", srv, err)
		}
		select {
		case <-ctx.Done():
			return
		case <-reloadCh:
		case <-time.After(4 * time.Second):
		}
	}
}

func fetchCloudICE(ctx context.Context, cfg HostConfig) []webrtc.ICEServer {
	fallback := []webrtc.ICEServer{{URLs: []string{"stun:stun.l.google.com:19302"}}}
	if cfg.ServerPassword == "" {
		return fallback
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, cfg.SignalServer+"/api/ice", nil)
	if err != nil {
		return fallback
	}
	req.Header.Set("X-Remote-Pass", cfg.ServerPassword)
	client := &http.Client{Timeout: 8 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return fallback
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fallback
	}
	var ir ICEResponse
	if err := json.NewDecoder(resp.Body).Decode(&ir); err == nil && len(ir.ICEServers) > 0 {
		return ir.ICEServers
	}
	return fallback
}

func connectCloudOnce(ctx context.Context, cfg HostConfig, cloudOnline *atomic.Bool, holder *SessionHolder) error {
	u, err := url.Parse(cfg.SignalServer)
	if err != nil {
		return err
	}
	switch u.Scheme {
	case "https":
		u.Scheme = "wss"
	case "http":
		u.Scheme = "ws"
	}
	u.Path = strings.TrimRight(u.Path, "/") + "/ws"
	q := u.Query()
	q.Set("role", "agent")
	q.Set("id", cfg.DeviceID)
	q.Set("name", cfg.DeviceName)
	q.Set("os", "windows")
	if cfg.ServerPassword != "" {
		q.Set("pass", cfg.ServerPassword)
	} else {
		q.Set("pair_pass_hash", computePairPassHash(cfg.DeviceID, cfg.PairPassword))
	}
	u.RawQuery = q.Encode()

	dialer := websocket.Dialer{HandshakeTimeout: 10 * time.Second}
	conn, _, err := dialer.DialContext(ctx, u.String(), nil)
	if err != nil {
		return err
	}
	defer conn.Close()

	cloudOnline.Store(true)
	log.Printf("[cloud] connected to %s as %s (%s)", cfg.SignalServer, cfg.DeviceName, cfg.DeviceID)

	go func() {
		<-ctx.Done()
		_ = conn.Close()
	}()

	var writeMu sync.Mutex
	sendSignal := func(m SignalMessage) {
		m.FromID = cfg.DeviceID
		writeMu.Lock()
		defer writeMu.Unlock()
		_ = conn.SetWriteDeadline(time.Now().Add(8 * time.Second))
		_ = conn.WriteJSON(m)
	}

	// Keepalive ping loop
	go func() {
		tk := time.NewTicker(20 * time.Second)
		defer tk.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-tk.C:
				writeMu.Lock()
				_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
				err := conn.WriteJSON(map[string]any{"type": "ping"})
				writeMu.Unlock()
				if err != nil {
					return
				}
			}
		}
	}()

	for {
		_, raw, err := conn.ReadMessage()
		if err != nil {
			return err
		}
		var msg SignalMessage
		if err := json.Unmarshal(raw, &msg); err != nil {
			continue
		}
		switch msg.Type {
		case "offer":
			ice := fetchCloudICE(ctx, cfg)
			holder.HandleOffer(msg, ice, sendSignal)
		case "candidate":
			holder.HandleCandidate(msg)
		case "disconnect":
			holder.HandleDisconnect(msg.FromID)
		}
	}
}
