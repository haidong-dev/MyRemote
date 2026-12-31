package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
)

const agentVersion = "v2.5.0-win"

// HostConfig is persisted in %APPDATA%\MyRemote\host-config.json on Windows
// (or ~/.config/myremote/host-config.json on Unix for testing).
type HostConfig struct {
	DeviceID       string `json:"device_id"`
	DeviceName     string `json:"device_name"`
	PairPassword   string `json:"pair_password"`
	LANPort        int    `json:"lan_port"`
	SignalServer   string `json:"signal_server"`
	ServerPassword string `json:"server_password"`
	Encoder        string `json:"encoder"` // auto | nvenc | qsv | amf | x264
	FPS            int    `json:"fps"`
}

var cfgMu sync.RWMutex

func supportDir() string {
	if runtime.GOOS == "windows" {
		if appData := strings.TrimSpace(os.Getenv("APPDATA")); appData != "" {
			return filepath.Join(appData, "MyRemote")
		}
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return filepath.Join(os.TempDir(), "MyRemote")
	}
	return filepath.Join(home, ".config", "myremote")
}

func hostConfigPath() string {
	return filepath.Join(supportDir(), "host-config.json")
}

func randomNineDigitCode() string {
	n, err := rand.Int(rand.Reader, big.NewInt(900000000))
	if err != nil {
		return fmt.Sprintf("%09d", time.Now().UnixNano()%900000000+100000000)
	}
	return fmt.Sprintf("%09d", n.Int64()+100000000)
}

func randomPairPassword(length int) string {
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

func defaultDeviceName() string {
	h, err := os.Hostname()
	if err != nil || strings.TrimSpace(h) == "" {
		return "My Windows PC"
	}
	return strings.TrimSpace(h)
}

func loadOrCreateHostConfig() HostConfig {
	cfgMu.Lock()
	defer cfgMu.Unlock()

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
		cfg.DeviceName = defaultDeviceName()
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
	if strings.TrimSpace(cfg.Encoder) == "" {
		cfg.Encoder = "auto"
		changed = true
	}
	if cfg.FPS <= 0 {
		cfg.FPS = 60
		changed = true
	}
	if changed {
		_ = saveHostConfigLocked(cfg)
	}
	return cfg
}

func saveHostConfig(cfg HostConfig) error {
	cfgMu.Lock()
	defer cfgMu.Unlock()
	return saveHostConfigLocked(cfg)
}

func saveHostConfigLocked(cfg HostConfig) error {
	dir := supportDir()
	if err := os.MkdirAll(dir, 0700); err != nil {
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
		// On Windows os.Rename may fail if destination exists on older filesystems; replace safely.
		_ = os.Remove(hostConfigPath())
		if err2 := os.Rename(tmpPath, hostConfigPath()); err2 != nil {
			_ = os.Remove(tmpPath)
			return err2
		}
	}
	return nil
}

func computePairPassHash(deviceID, pairPass string) string {
	devID := strings.ReplaceAll(strings.ReplaceAll(strings.TrimSpace(deviceID), " ", ""), "-", "")
	sum := sha256.Sum256([]byte(devID + ":" + strings.TrimSpace(pairPass)))
	return hex.EncodeToString(sum[:])
}

func isBlockedOverlayIP(ip net.IP) bool {
	ip4 := ip.To4()
	if ip4 == nil {
		return true
	}
	// Block Clash/Mihomo fake-IP (198.18.0.0/15) and CGNAT/Tailscale (100.64.0.0/10) for LAN QR primary IP
	if ip4[0] == 198 && (ip4[1] == 18 || ip4[1] == 19) {
		return true
	}
	if ip4[0] == 100 && ip4[1] >= 64 && ip4[1] <= 127 {
		return true
	}
	return false
}

// detectPrimaryLANIPv4 picks the best LAN IPv4 address on Windows/macOS, skipping virtual Hyper-V/WSL/VPN adapters.
func detectPrimaryLANIPv4() string {
	if conn, err := net.Dial("udp", "1.1.1.1:80"); err == nil {
		if addr, ok := conn.LocalAddr().(*net.UDPAddr); ok && addr.IP != nil {
			ip4 := addr.IP.To4()
			if ip4 != nil && !ip4.IsLoopback() && !ip4.IsLinkLocalUnicast() && !isBlockedOverlayIP(ip4) {
				_ = conn.Close()
				return ip4.String()
			}
		}
		_ = conn.Close()
	}
	ifaces, err := net.Interfaces()
	if err != nil {
		return "127.0.0.1"
	}
	var fallback string
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		lower := strings.ToLower(iface.Name)
		if strings.Contains(lower, "wsl") || strings.Contains(lower, "vethernet") ||
			strings.Contains(lower, "docker") || strings.Contains(lower, "vmware") ||
			strings.Contains(lower, "virtualbox") || strings.Contains(lower, "utun") ||
			strings.Contains(lower, "clash") || strings.Contains(lower, "mihomo") {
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
			if ip4[0] == 192 && ip4[1] == 168 {
				return ip4.String()
			}
			if fallback == "" {
				fallback = ip4.String()
			}
		}
	}
	if fallback != "" {
		return fallback
	}
	return "127.0.0.1"
}
