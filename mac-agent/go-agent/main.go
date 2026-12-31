package main

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/gorilla/websocket"
	"github.com/pion/interceptor"
	"github.com/pion/rtcp"
	"github.com/pion/rtp"
	"github.com/pion/rtp/codecs"
	"github.com/pion/transport/v3"
	"github.com/pion/transport/v3/stdnet"
	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
)

const (
	agentVersion        = "v0.7.0"
	relayMaxKbps        = 4200  // Shanghai Lighthouse physical egress is ~4.89Mbps; keep safe headroom for audio/SCTP/ICE
	wanP2PMaxKbps       = 9000  // Mobile 4G/5G WAN P2P cap (keeps cellular buffers clean)
	desktopWanP2PMax    = 12000 // Desktop WAN P2P cap: crisp 2940x1912 text while avoiding residential uplink microburst NACK storms during window drags
	wanInitialKbps      = 5500  // Safe mobile WAN P2P slow-start ceiling before gentle probing
	desktopWanInitKbps  = 8000  // Crisp desktop WAN P2P slow-start ceiling before probing up to 12Mbps
	p2pMaxKbps          = 24000 // True 2x Retina 60fps on clean LAN P2P
	startDesktopKbps    = 4000  // Crisp yet safe desktop slow-start
	startMobileKbps     = 2400
	minBitrateKbps      = 600   // Allow cellular hotspot / weak relay to drop below 1.2Mbps without bufferbloat
)

type SignalMessage struct {
	Type       string          `json:"type"`
	TargetID   string          `json:"target_id,omitempty"`
	FromID     string          `json:"from_id,omitempty"`
	SessionID  string          `json:"session_id,omitempty"`
	Portrait   bool            `json:"portrait,omitempty"`
	Codec      string          `json:"codec,omitempty"`
	IceRestart bool            `json:"ice_restart,omitempty"`
	DisplayID  uint32          `json:"display_id,omitempty"`
	AuxStream  bool            `json:"aux_stream,omitempty"`
	Payload    json.RawMessage `json:"payload,omitempty"`
}

type ICEResponse struct {
	ICEServers       []webrtc.ICEServer `json:"ice_servers"`
	ICEExpiresAt     int64              `json:"ice_expires_at,omitempty"`
	WSToken          string             `json:"ws_token,omitempty"`
	WSTokenExpiresAt int64              `json:"ws_token_expires_at,omitempty"`
}

type ActiveSession struct {
	controllerID string
	sessionID    string
	codecLabel   string
	isPortrait   bool
	pc           *webrtc.PeerConnection
	dc           *webrtc.DataChannel
	fileDC       *webrtc.DataChannel
	dcMu         sync.RWMutex
	dcReady      chan struct{}
	dcReadyOnce  sync.Once

	ctrlQMu     sync.Mutex
	ctrlQueue   [][]byte
	ctrlQBytes  int
	ctrlWakeCh  chan struct{}
	ctrlDone    chan struct{}
	ctrlDrained atomic.Bool

	fileQMu            sync.Mutex
	fileQueue          []queuedFileItem
	fileQBytes         int
	fileDropActive     bool
	fileDropTransferID string
	fileWakeCh         chan struct{}

	cmd         *exec.Cmd
	stdin       io.WriteCloser
	stdinMu     sync.Mutex
	pipeWG      sync.WaitGroup
	closed      bool
	closeMu     sync.Mutex
	stopMonitor chan struct{}
	onClosed    func(*ActiveSession)

	rateMu                sync.Mutex
	qualitySendMu         sync.Mutex
	pendingQualityPayload []byte
	pendingQualityDirty   bool
	isRelay               bool
	pathKnown             bool
	dcOpen                bool
	clientRequestedKbps   int
	currentBitrateKbps    int
	currentAdaptiveFps    int
	userMaxFps            int
	congestionCapKbps     int
	learnedCeilingKbps    int // Remembered safe bitrate ceiling below recent loss cliff (eliminates sawtooth freeze loops!)
	learnedCeilingAt      time.Time
	pacerHitCount         int
	lastPacerHitAt        time.Time
	probeTicks            int
	rembKbps              int
	rembAt                time.Time
	wasLowBitrate         bool
	isWanP2P              bool
	cleanTicks            int
	fpsCleanTicks         int
	currentAdaptiveScale  float64
	resCleanTicks         int
	resLowTicks           int
	baselineRttMs         float64
	lastRttMs             float64
	rttSpikeTicks         int
	rttUpdatedAt          time.Time
	pendingKeyframeReq    bool
	nackCountWindow       int
	maxFracLostWindow     uint8
	lastKeyframeAt        time.Time
	connectedAt           time.Time
	lastSentRelayFlag     bool
	hasSentQuality        bool

	pointerSeqMu   sync.Mutex
	lastPointerSeq uint64

	kfMu             sync.Mutex
	lastKeyframe     []byte
	lastKeyframeDur  uint32
	lastVideoAt      time.Time
	cachedKfLogged   bool
	sentVideoLogged  bool
	awaitingKeyframe bool
	videoChClosed    bool
	replayKfFn       func()

	aiOp *aiOperator
}

type wsBridge struct {
	mu     sync.RWMutex
	sendFn func(SignalMessage)
	gen    uint64
}

func (b *wsBridge) set(fn func(SignalMessage)) uint64 {
	b.mu.Lock()
	b.gen++
	b.sendFn = fn
	g := b.gen
	b.mu.Unlock()
	return g
}

func (b *wsBridge) clear(gen uint64) {
	b.mu.Lock()
	if b.gen == gen {
		b.sendFn = nil
	}
	b.mu.Unlock()
}

func (b *wsBridge) send(msg SignalMessage) {
	b.mu.RLock()
	fn := b.sendFn
	b.mu.RUnlock()
	if fn != nil {
		fn(msg)
	}
}

type sessionHolder struct {
	mu  sync.Mutex
	cur *ActiveSession
	aux map[string]*ActiveSession // Secondary multi-monitor streams keyed by controllerID (max 4)
}

func (h *sessionHolder) closeActive() {
	h.mu.Lock()
	s := h.cur
	h.cur = nil
	var auxList []*ActiveSession
	for k, a := range h.aux {
		auxList = append(auxList, a)
		delete(h.aux, k)
	}
	h.mu.Unlock()
	for _, a := range auxList {
		a.close()
	}
	if s != nil {
		s.close()
	}
}

func (h *sessionHolder) findSession(controllerID, sessionID string) *ActiveSession {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.cur != nil && h.cur.controllerID == controllerID && sessionIDMatches(h.cur.sessionID, sessionID) {
		return h.cur
	}
	if a, ok := h.aux[controllerID]; ok && sessionIDMatches(a.sessionID, sessionID) {
		return a
	}
	return nil
}

func (h *sessionHolder) removeSession(target *ActiveSession) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.cur == target {
		h.cur = nil
		return true
	}
	if h.aux != nil && target != nil {
		if a, ok := h.aux[target.controllerID]; ok && a == target {
			delete(h.aux, target.controllerID)
			return true
		}
	}
	return false
}

func (h *sessionHolder) status() (bool, string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.cur != nil && !h.cur.isClosed() {
		if len(h.aux) > 0 {
			return true, fmt.Sprintf("%s · %d屏", h.cur.codecLabel, len(h.aux)+1)
		}
		return true, h.cur.codecLabel
	}
	return false, ""
}

var (
	_, cgnatOverlayNet, _  = net.ParseCIDR("100.64.0.0/10")      // Tailscale / CGNAT virtual overlay (avoids overseas DERP lax/tok hijack!)
	_, fakeIPOverlayNet, _ = net.ParseCIDR("198.18.0.0/15")      // Clash / Mihomo Fake-IP TUN
	_, tailscaleV6Net, _   = net.ParseCIDR("fd7a:115c:a1e0::/48") // Tailscale IPv6 overlay
)

// isPrivateLANIP checks whether an IP belongs to RFC1918 private IPv4 or IPv6 ULA (excluding Tailscale overlay).
func isPrivateLANIP(ip net.IP) bool {
	if ip == nil {
		return false
	}
	if isBlockedOverlayIP(ip) {
		return false
	}
	return ip.IsPrivate()
}

// bufferedUDPNet wraps stdnet.Net to raise macOS default 9KB UDP socket buffers to 2MB,
// eliminating kernel ENOBUFS silent drops during high-bitrate IDR bursts and NACK retransmits.
type bufferedUDPNet struct {
	*stdnet.Net
}

func tuneUDPBuffer(conn any) {
	if u, ok := conn.(*net.UDPConn); ok {
		_ = u.SetWriteBuffer(2 * 1024 * 1024)
		_ = u.SetReadBuffer(2 * 1024 * 1024)
	}
}

func (b *bufferedUDPNet) ListenUDP(network string, locAddr *net.UDPAddr) (transport.UDPConn, error) {
	c, err := b.Net.ListenUDP(network, locAddr)
	if err == nil {
		tuneUDPBuffer(c)
	}
	return c, err
}

func (b *bufferedUDPNet) DialUDP(network string, laddr, raddr *net.UDPAddr) (transport.UDPConn, error) {
	c, err := b.Net.DialUDP(network, laddr, raddr)
	if err == nil {
		tuneUDPBuffer(c)
	}
	return c, err
}

func (b *bufferedUDPNet) ListenPacket(network, address string) (net.PacketConn, error) {
	c, err := b.Net.ListenPacket(network, address)
	if err == nil {
		tuneUDPBuffer(c)
	}
	return c, err
}

func isBlockedOverlayIP(ip net.IP) bool {
	if ip == nil {
		return false
	}
	if ip.IsLoopback() || ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() {
		return true
	}
	if v4 := ip.To4(); v4 != nil {
		if cgnatOverlayNet != nil && cgnatOverlayNet.Contains(v4) {
			return true
		}
		if fakeIPOverlayNet != nil && fakeIPOverlayNet.Contains(v4) {
			return true
		}
		return false
	}
	if tailscaleV6Net != nil && tailscaleV6Net.Contains(ip) {
		return true
	}
	return false
}

func isBlockedOverlayInterface(name string) bool {
	lower := strings.ToLower(strings.TrimSpace(name))
	for _, prefix := range []string{
		"utun", "tun", "tap", "tailscale", "wg",
		"awdl", "llw", "anpi", "ap", "bridge", "gif", "stf", "lo", "nan",
	} {
		if strings.HasPrefix(lower, prefix) {
			return true
		}
	}
	return false
}

func isBlockedCandidateString(cand string) bool {
	if strings.Contains(cand, " 169.254.") || strings.Contains(cand, " fe80:") || strings.Contains(cand, " fd7a:115c:a1e0:") {
		return true
	}
	fields := strings.Fields(cand)
	if len(fields) >= 5 {
		if ip := net.ParseIP(fields[4]); ip != nil && isBlockedOverlayIP(ip) {
			return true
		}
	}
	return false
}

func stripBlockedCandidatesFromSDP(sdp string) string {
	lines := strings.Split(sdp, "\r\n")
	out := make([]string, 0, len(lines))
	for _, line := range lines {
		if strings.HasPrefix(line, "a=candidate:") && isBlockedCandidateString(line) {
			continue
		}
		out = append(out, line)
	}
	return strings.Join(out, "\r\n")
}

func (s *ActiveSession) storeKeyframe(frame []byte, durUs uint32) {
	cp := make([]byte, len(frame))
	copy(cp, frame)
	s.kfMu.Lock()
	s.lastKeyframe = cp
	s.lastKeyframeDur = durUs
	first := !s.cachedKfLogged
	if first {
		s.cachedKfLogged = true
	}
	s.kfMu.Unlock()
	if first {
		log.Printf("[session] cached initial IDR keyframe from capture-helper (%d bytes)", len(cp))
	}
}

func (s *ActiveSession) triggerReplayCachedKeyframe() {
	s.kfMu.Lock()
	fn := s.replayKfFn
	s.kfMu.Unlock()
	if fn != nil {
		fn()
	}
}

func (s *ActiveSession) requestKeyframeThrottled(force bool, replayCached bool) bool {
	s.rateMu.Lock()
	minGap := 500 * time.Millisecond
	if s.isRelay || s.currentBitrateKbps < 5000 {
		minGap = 1500 * time.Millisecond
	}
	if force {
		minGap = 250 * time.Millisecond
	}
	now := time.Now()
	if !s.lastKeyframeAt.IsZero() && now.Sub(s.lastKeyframeAt) < minGap {
		s.rateMu.Unlock()
		return false
	}
	s.lastKeyframeAt = now
	s.pendingKeyframeReq = false
	s.rateMu.Unlock()
	s.sendHelper([]byte(`{"type":"keyframe"}`))

	if replayCached {
		// On a static/idle Mac screen, ScreenCaptureKit emits zero new frames until pixels change.
		// Replay the latest cached IDR keyframe immediately so iOS/web never sits on a black screen waiting for PLI!
		s.kfMu.Lock()
		idle := s.lastVideoAt.IsZero() || time.Since(s.lastVideoAt) > 350*time.Millisecond
		hasKf := len(s.lastKeyframe) > 0
		s.kfMu.Unlock()
		if idle && hasKf {
			s.triggerReplayCachedKeyframe()
		}
	}
	return true
}

func (s *ActiveSession) flushPendingQuality(needKf bool) {
	s.qualitySendMu.Lock()
	for {
		s.rateMu.Lock()
		if !s.pendingQualityDirty {
			s.rateMu.Unlock()
			break
		}
		payload := s.pendingQualityPayload
		s.pendingQualityDirty = false
		s.rateMu.Unlock()
		if len(payload) > 0 {
			s.sendHelper(payload)
		}
	}
	s.qualitySendMu.Unlock()
	if needKf {
		s.requestKeyframeThrottled(false, true)
	}
}

func (s *ActiveSession) detectICEPath() {
	if s.isClosed() || s.pc == nil {
		return
	}
	sctp := s.pc.SCTP()
	if sctp == nil {
		return
	}
	dtls := sctp.Transport()
	if dtls == nil {
		return
	}
	iceT := dtls.ICETransport()
	if iceT == nil {
		return
	}
	pair, err := iceT.GetSelectedCandidatePair()
	if err != nil || pair == nil {
		return
	}
	localIP := net.IP(nil)
	remoteIP := net.IP(nil)
	if pair.Local != nil {
		localIP = net.ParseIP(pair.Local.Address)
	}
	if pair.Remote != nil {
		remoteIP = net.ParseIP(pair.Remote.Address)
	}
	relay := (pair.Local != nil && pair.Local.Typ == webrtc.ICECandidateTypeRelay) ||
		(pair.Remote != nil && pair.Remote.Typ == webrtc.ICECandidateTypeRelay) ||
		isBlockedOverlayIP(localIP) || isBlockedOverlayIP(remoteIP)

	// True LAN P2P requires BOTH endpoints to be RFC1918/ULA private LAN IPs.
	// Public global IPv6 Host candidates on 4G/5G cellular must be treated as WAN P2P, never 24Mbps LAN!
	bothPrivateLAN := isPrivateLANIP(localIP) && isPrivateLANIP(remoteIP)
	wanP2P := !relay && !bothPrivateLAN

	s.rateMu.Lock()
	prevKnown := s.pathKnown
	prevRelay := s.isRelay
	prevWan := s.isWanP2P
	changed := !prevKnown || prevRelay != relay || prevWan != wanP2P
	s.pathKnown = true
	s.isRelay = relay
	s.isWanP2P = wanP2P
	var needKf bool
	if changed {
		localStr, remoteStr := "?", "?"
		if pair.Local != nil {
			localStr = fmt.Sprintf("%s:%s", pair.Local.Typ.String(), pair.Local.Address)
		}
		if pair.Remote != nil {
			remoteStr = fmt.Sprintf("%s:%s", pair.Remote.Typ.String(), pair.Remote.Address)
		}
		log.Printf("[session] ICE path detected: relay=%v wan=%v (local=%s remote=%s)", relay, wanP2P, localStr, remoteStr)
		// Path upgraded (Relay -> P2P or WAN -> LAN): clear stale low ceiling learned on the worse path!
		if prevKnown && ((prevRelay && !relay) || (prevWan && !wanP2P && !relay)) {
			s.learnedCeilingKbps = 0
			s.congestionCapKbps = 0
			s.pacerHitCount = 0
			s.lastPacerHitAt = time.Time{}
			s.probeTicks = 0
			s.baselineRttMs = 0
			s.rttSpikeTicks = 0
		}
		if relay && s.congestionCapKbps > relayMaxKbps {
			s.congestionCapKbps = relayMaxKbps
		}
		needKf = s.applyEffectiveBitrateLocked("ice_path", 0)
	}
	s.rateMu.Unlock()
	if changed {
		s.flushPendingQuality(needKf)
	}
}

func (s *ActiveSession) markDataChannelOpen() {
	s.dcReadyOnce.Do(func() {
		if s.dcReady != nil {
			close(s.dcReady)
		}
	})
	s.rateMu.Lock()
	var needKf bool
	opened := false
	if !s.dcOpen {
		s.dcOpen = true
		opened = true
		needKf = s.applyEffectiveBitrateLocked("dc_open", 0)
	}
	s.rateMu.Unlock()
	if opened {
		s.flushPendingQuality(needKf)
	}
}

func (s *ActiveSession) handleClientQuality(kbps int) {
	if kbps < minBitrateKbps {
		kbps = minBitrateKbps
	}
	if kbps > p2pMaxKbps {
		kbps = p2pMaxKbps
	}
	s.rateMu.Lock()
	s.clientRequestedKbps = kbps
	// Never let client immediately jump above safe cap; allow rapid smooth ramp on clean P2P
	needKf := s.applyEffectiveBitrateLocked("client_quality", 0)
	s.rateMu.Unlock()
	s.flushPendingQuality(needKf)
}

func (s *ActiveSession) updateDisplayMode(portrait bool) {
	s.rateMu.Lock()
	changed := s.isPortrait != portrait
	s.isPortrait = portrait
	var needKf bool
	if changed {
		needKf = s.applyEffectiveBitrateLocked("display_mode", 0)
	}
	s.rateMu.Unlock()
	if changed {
		s.flushPendingQuality(needKf)
	}
}

func (s *ActiveSession) isPortraitSlice() bool {
	if s == nil {
		return false
	}
	s.rateMu.Lock()
	defer s.rateMu.Unlock()
	return s.isPortrait
}

func (s *ActiveSession) updateUserMaxFps(fps int) {
	if fps < 5 {
		fps = 5
	}
	if fps > 120 {
		fps = 120
	}
	s.rateMu.Lock()
	s.userMaxFps = fps
	if s.currentAdaptiveFps == 0 || s.currentAdaptiveFps > fps {
		s.currentAdaptiveFps = fps
	}
	s.fpsCleanTicks = 0
	s.rateMu.Unlock()
}

func (s *ActiveSession) recordRTCPFeedback(fracLost uint8, nacks int, rembBps float32) {
	s.rateMu.Lock()
	if fracLost > s.maxFracLostWindow {
		s.maxFracLostWindow = fracLost
	}
	s.nackCountWindow += nacks
	if rembBps > 0 {
		rk := int(rembBps / 1000.0)
		if rk >= minBitrateKbps {
			s.rembKbps = rk
			s.rembAt = time.Now()
		}
	}
	s.rateMu.Unlock()
}

func (s *ActiveSession) recordClientNetMetrics(rttMs float64) {
	if rttMs <= 0 || rttMs > 5000 {
		return
	}
	s.rateMu.Lock()
	s.lastRttMs = rttMs
	s.rttUpdatedAt = time.Now()
	if s.baselineRttMs <= 0 || rttMs < s.baselineRttMs {
		s.baselineRttMs = rttMs
	} else {
		// Slowly adapt baseline upward in case the underlying network legitimately changes
		s.baselineRttMs = s.baselineRttMs*0.985 + rttMs*0.015
	}
	s.rateMu.Unlock()
}

func (s *ActiveSession) linkMaxKbpsLocked() int {
	if s.pathKnown && !s.isRelay {
		if s.isWanP2P {
			if s.isPortrait {
				return wanP2PMaxKbps
			}
			return desktopWanP2PMax
		}
		return p2pMaxKbps
	}
	return relayMaxKbps
}

func (s *ActiveSession) computeMaxCapLocked() int {
	// Protect DTLS + SCTP DataChannel open handshake before blasting high bitrate
	if !s.dcOpen {
		if s.isPortrait {
			return startMobileKbps
		}
		return startDesktopKbps
	}
	capKbps := s.linkMaxKbpsLocked()
	if s.learnedCeilingKbps > 0 && s.learnedCeilingKbps < capKbps {
		capKbps = s.learnedCeilingKbps
	}
	if s.congestionCapKbps > 0 && s.congestionCapKbps < capKbps {
		capKbps = s.congestionCapKbps
	}
	// Do NOT apply browser REMB as a hard cap on desktop VFR streams:
	// static screens send near-0 bps, causing browser REMB to decay to ~1.5Mbps and crash text quality on any tiny NACK!
	if capKbps < minBitrateKbps {
		capKbps = minBitrateKbps
	}
	return capKbps
}

func (s *ActiveSession) applyEffectiveBitrateLocked(reason string, overrideCap int) bool {
	capKbps := s.computeMaxCapLocked()
	if overrideCap > 0 && overrideCap < capKbps {
		capKbps = overrideCap
	}
	desired := s.clientRequestedKbps
	if desired <= 0 {
		if s.isPortrait {
			desired = startMobileKbps
		} else {
			desired = startDesktopKbps
		}
	}
	if desired > capKbps {
		desired = capKbps
	}
	if s.isRelay && !s.hasSentQuality && desired > 3200 {
		// Gentle initial bitrate on relay links while giving enough headroom for crisp Retina Chinese text
		desired = 3200
	}
	// Smooth upward ramp: gentle on relay / mobile cellular, responsive on desktop fiber WAN/LAN P2P
	if desired > s.currentBitrateKbps {
		var maxJump int
		if s.isRelay {
			if s.pacerHitCount > 0 {
				maxJump = s.currentBitrateKbps + 200
			} else {
				maxJump = s.currentBitrateKbps + 350
			}
		} else if s.congestionCapKbps > 0 {
			if s.isPortrait {
				maxJump = s.currentBitrateKbps + 800
			} else {
				maxJump = s.currentBitrateKbps + 1200
			}
		} else if s.isWanP2P {
			if s.isPortrait {
				maxJump = s.currentBitrateKbps + 800
			} else {
				maxJump = s.currentBitrateKbps + 1400
			}
		} else if s.currentBitrateKbps < 6000 {
			maxJump = max(s.currentBitrateKbps*2, 6000)
		} else {
			maxJump = s.currentBitrateKbps + 6000
		}
		if desired > maxJump {
			desired = maxJump
		}
	}
	if desired < minBitrateKbps {
		desired = minBitrateKbps
	}
	effRelay := !s.pathKnown || s.isRelay
	needKf := false
	if desired != s.currentBitrateKbps || !s.hasSentQuality || s.lastSentRelayFlag != effRelay {
		prevKbps := s.currentBitrateKbps
		s.currentBitrateKbps = desired
		s.lastSentRelayFlag = effRelay
		s.hasSentQuality = true
		if desired < 2400 {
			s.wasLowBitrate = true
		}
		s.pendingQualityPayload = []byte(fmt.Sprintf(`{"type":"quality","kbps":%d,"relay":%v}`, desired, effRelay))
		s.pendingQualityDirty = true
		// When recovering from blurry low-bitrate back to crisp Retina (>=3200kbps), force ONE clean IDR refresh
		// so a static desktop immediately sharpens instead of leaving the old blurry frame on screen!
		if s.wasLowBitrate && desired >= 3200 && desired > prevKbps {
			s.wasLowBitrate = false
			needKf = true
		}
		if reason != "client_quality" {
			log.Printf("[session] ABR(%s) -> %d kbps (relay=%v wan=%v cap=%d ceil=%d req=%d)", reason, desired, s.isRelay, s.isWanP2P, capKbps, s.learnedCeilingKbps, s.clientRequestedKbps)
		}
	}
	return needKf
}

func (s *ActiveSession) runCongestionTick() {
	s.detectICEPath()

	s.rateMu.Lock()
	needPendingKf := s.pendingKeyframeReq
	fracLost := s.maxFracLostWindow
	nacks := s.nackCountWindow
	s.maxFracLostWindow = 0
	s.nackCountWindow = 0

	if s.pc == nil || s.pc.ConnectionState() != webrtc.PeerConnectionStateConnected {
		s.rateMu.Unlock()
		return
	}

	var qualityNeedKf bool
	lossPct := float64(fracLost) / 256.0
	inStartupGrace := !s.connectedAt.IsZero() && time.Since(s.connectedAt) < 3*time.Second
	rttFresh := !s.rttUpdatedAt.IsZero() && time.Since(s.rttUpdatedAt) < 3*time.Second
	// Only trigger pre-loss RTT backoff on genuine severe bufferbloat (e.g. >180ms and +100ms above baseline),
	// NEVER on normal WAN P2P jitter (60ms -> 120ms)!
	rttInflated := rttFresh && s.baselineRttMs > 0 && s.lastRttMs >= 180 && (s.lastRttMs-s.baselineRttMs) >= 100
	if rttInflated && !inStartupGrace {
		s.rttSpikeTicks++
	} else if rttFresh && s.baselineRttMs > 0 && (s.lastRttMs-s.baselineRttMs) <= 45 {
		s.rttSpikeTicks = 0
	}

	// Ignore isolated small jitter/retransmits (e.g. 3 packets out of 6 on a static screen = 49.6% RTCP FractionLost!)
	if nacks >= 20 || (lossPct >= 0.14 && nacks >= 10) {
		// Genuine severe congestion: fast multiplicative decrease + learn safe ceiling (no artificial 3000kbps floor on weak relay!)
		cliff := s.currentBitrateKbps
		if !inStartupGrace {
			ceilFloor := 1200
			if s.isRelay {
				ceilFloor = minBitrateKbps
			}
			safeCeiling := max(ceilFloor, int(float64(cliff)*0.78))
			if s.learnedCeilingKbps == 0 || safeCeiling < s.learnedCeilingKbps {
				s.learnedCeilingKbps = safeCeiling
			}
			s.learnedCeilingAt = time.Now()
		}
		s.probeTicks = 0
		next := max(minBitrateKbps, int(float64(cliff)*0.68))
		s.congestionCapKbps = next
		s.cleanTicks = 0
		s.fpsCleanTicks = 0
		s.resCleanTicks = 0
		qualityNeedKf = s.applyEffectiveBitrateLocked(fmt.Sprintf("rtcp_severe_loss=%.1f%%_nack=%d_ceil=%d", lossPct*100, nacks, s.learnedCeilingKbps), 0)
	} else if nacks >= 10 || (lossPct >= 0.06 && nacks >= 6) {
		cliff := s.currentBitrateKbps
		if !inStartupGrace {
			ceilFloor := 1500
			if s.isRelay {
				ceilFloor = minBitrateKbps
			}
			safeCeiling := max(ceilFloor, int(float64(cliff)*0.85))
			if s.learnedCeilingKbps == 0 || safeCeiling < s.learnedCeilingKbps {
				s.learnedCeilingKbps = safeCeiling
			}
			s.learnedCeilingAt = time.Now()
		}
		s.probeTicks = 0
		next := max(minBitrateKbps, int(float64(cliff)*0.82))
		s.congestionCapKbps = next
		s.cleanTicks = 0
		s.fpsCleanTicks = 0
		s.resCleanTicks = 0
		qualityNeedKf = s.applyEffectiveBitrateLocked(fmt.Sprintf("rtcp_loss=%.1f%%_nack=%d_ceil=%d", lossPct*100, nacks, s.learnedCeilingKbps), 0)
	} else if s.rttSpikeTicks >= 4 && s.currentBitrateKbps > minBitrateKbps {
		// Pre-loss queue delay backoff (GCC-inspired): drain severe router bufferbloat BEFORE packet loss freezes the screen!
		next := max(minBitrateKbps, int(float64(s.currentBitrateKbps)*0.85))
		s.congestionCapKbps = next
		s.probeTicks = 0
		s.cleanTicks = 0
		s.fpsCleanTicks = 0
		s.resCleanTicks = 0
		s.rttSpikeTicks = 0
		qualityNeedKf = s.applyEffectiveBitrateLocked(fmt.Sprintf("rtt_delay=%.0fms_base=%.0fms", s.lastRttMs, s.baselineRttMs), 0)
	} else if nacks <= 3 {
		s.cleanTicks++
		s.fpsCleanTicks++
		s.resCleanTicks++
		s.probeTicks++
		if s.pacerHitCount > 0 && !s.lastPacerHitAt.IsZero() && time.Since(s.lastPacerHitAt) >= 10*time.Second {
			s.pacerHitCount--
			s.lastPacerHitAt = time.Now()
		}
		linkMax := s.linkMaxKbpsLocked()
		probeWait := 10
		probeStep := 500
		if s.isRelay {
			if s.learnedCeilingKbps > 0 && s.learnedCeilingKbps < 2600 {
				// Fast recovery out of temporary congestion floor (600->2600 in ~15s once clean, even after pacer hits!)
				probeWait = 4
				probeStep = 550
			} else if s.pacerHitCount > 0 {
				probeWait = min(16, 8+s.pacerHitCount*2)
				probeStep = 300
			} else {
				probeWait = 8
				probeStep = 350
			}
		} else if !s.isPortrait {
			probeWait = 7
			probeStep = 800
		}
		// Gently probe above learnedCeilingKbps after continuous clean seconds
		if s.learnedCeilingKbps > 0 && s.probeTicks >= probeWait {
			s.probeTicks = 0
			nextCeil := s.learnedCeilingKbps + probeStep
			if nextCeil >= linkMax {
				s.learnedCeilingKbps = 0
			} else {
				s.learnedCeilingKbps = nextCeil
			}
		}
		recoverNeed := 2
		if s.isRelay {
			if s.pacerHitCount > 0 {
				recoverNeed = min(8, 4+s.pacerHitCount)
			} else if s.congestionCapKbps >= 2400 {
				recoverNeed = 3
			}
		} else if s.pacerHitCount > 0 {
			recoverNeed = min(6, 3+s.pacerHitCount)
		}
		if s.congestionCapKbps > 0 && s.cleanTicks >= recoverNeed {
			// Crisp additive recovery back up to learned safe ceiling (never overshoots cliff!)
			step := 700
			if s.isRelay {
				if s.pacerHitCount > 0 {
					step = 200
				} else {
					step = 350
				}
			} else if !s.isPortrait {
				step = 1000
			} else if s.congestionCapKbps >= 5000 {
				step = 900
			}
			targetMax := linkMax
			if s.learnedCeilingKbps > 0 && s.learnedCeilingKbps < targetMax {
				targetMax = s.learnedCeilingKbps
			}
			nextCap := s.congestionCapKbps + step
			if nextCap >= targetMax {
				s.congestionCapKbps = 0 // recovered cleanly to safe ceiling
			} else {
				s.congestionCapKbps = nextCap
			}
			s.cleanTicks = 0
			qualityNeedKf = s.applyEffectiveBitrateLocked("rtcp_recover", 0)
		} else if s.congestionCapKbps == 0 && s.dcOpen && s.pathKnown {
			// On WAN P2P, smoothly ramp to initial ceiling (8M desktop / 5.5M mobile), then probe upward cleanly
			effTarget := s.computeMaxCapLocked()
			wanInit := wanInitialKbps
			wanProbeWait := 6
			wanProbeStep := 500
			if !s.isPortrait {
				wanInit = desktopWanInitKbps
				wanProbeWait = 4
				wanProbeStep = 900
			}
			if s.isWanP2P && s.learnedCeilingKbps == 0 && s.currentBitrateKbps >= wanInit {
				if s.probeTicks < wanProbeWait {
					effTarget = s.currentBitrateKbps
				} else {
					s.probeTicks = 0
					effTarget = min(effTarget, s.currentBitrateKbps+wanProbeStep)
				}
			}
			if s.currentBitrateKbps < s.clientRequestedKbps && s.currentBitrateKbps < effTarget {
				qualityNeedKf = s.applyEffectiveBitrateLocked("slow_start_ramp", effTarget)
			}
		}
	}

	// Zero-flicker adaptive FPS on 2940x1912 desktop so bits-per-frame stays high enough for razor-sharp scrolling text
	// AND ultra-weak cellular hotspot links drop to 15-20fps to eliminate queue latency!
	// Wide hysteresis bands (especially 2200<->3000kbps for 24<->30fps) prevent relay oscillation.
	var nextFps int
	if !s.isPortrait && s.dcOpen {
		curFps := s.currentAdaptiveFps
		if curFps == 0 {
			curFps = 60
		}
		maxAllowedFps := 60
		if s.userMaxFps > 0 {
			maxAllowedFps = s.userMaxFps
		}
		if s.currentBitrateKbps <= 1100 && curFps > 15 {
			nextFps = 15
		} else if s.currentBitrateKbps <= 1650 && curFps > 20 {
			nextFps = 20
		} else if s.currentBitrateKbps <= 2200 && curFps > 24 {
			nextFps = 24
		} else if s.currentBitrateKbps <= 5200 && curFps > 30 {
			nextFps = 30
		} else if s.currentBitrateKbps <= 7200 && curFps > 45 {
			nextFps = 45
		} else if s.currentBitrateKbps >= 1500 && curFps == 15 && s.fpsCleanTicks >= 4 {
			nextFps = 20
		} else if s.currentBitrateKbps >= 2150 && curFps == 20 && s.fpsCleanTicks >= 4 {
			nextFps = 24
		} else if s.currentBitrateKbps >= 3000 && curFps == 24 && s.fpsCleanTicks >= 5 {
			nextFps = 30
		} else if s.currentBitrateKbps >= 6000 && curFps == 30 && s.fpsCleanTicks >= 3 {
			nextFps = 45
		} else if s.currentBitrateKbps >= 8600 && curFps < 60 && s.fpsCleanTicks >= 3 {
			nextFps = 60
		}
		if nextFps > maxAllowedFps {
			nextFps = maxAllowedFps
		}
		if nextFps == curFps {
			nextFps = 0
		}
		if nextFps > 0 {
			s.currentAdaptiveFps = nextFps
			s.fpsCleanTicks = 0
		}
	}

	// Keep true 2x Retina 1:1 (scale=1.0) on all normal and moderate links (NO fractional 0.67 scaling that blurs macOS fonts!).
	// Only drop to integer 0.50 (1x logical) under extreme sustained congestion (<=800kbps for >=6s), and snap back quickly at >=1300kbps.
	var nextScale float64
	if !s.isPortrait && s.dcOpen {
		curScale := s.currentAdaptiveScale
		if curScale <= 0 {
			curScale = 1.0
			s.currentAdaptiveScale = 1.0
		}
		if s.currentBitrateKbps <= 800 {
			s.resLowTicks++
		} else {
			s.resLowTicks = 0
		}
		if curScale > 0.55 && s.currentBitrateKbps <= 800 && s.resLowTicks >= 6 {
			nextScale = 0.50
		} else if curScale < 0.95 && s.currentBitrateKbps >= 1300 && s.resCleanTicks >= 3 && s.rttSpikeTicks == 0 {
			nextScale = 1.0
		}
		if nextScale > 0 {
			s.currentAdaptiveScale = nextScale
			s.resCleanTicks = 0
			s.resLowTicks = 0
		}
	}
	s.rateMu.Unlock()

	s.flushPendingQuality(qualityNeedKf)
	if needPendingKf {
		s.requestKeyframeThrottled(true, true)
	}
	if nextFps > 0 {
		s.sendHelper([]byte(fmt.Sprintf(`{"type":"adaptive_fps","fps":%d}`, nextFps)))
	}
	if nextScale > 0 {
		log.Printf("[session] Adaptive resolution scale -> %.2f (kbps=%d relay=%v)", nextScale, s.currentBitrateKbps, s.isRelay)
		s.sendHelper([]byte(fmt.Sprintf(`{"type":"adaptive_scale","scale":%.2f}`, nextScale)))
	}
}

type queuedFileItem struct {
	raw        []byte
	transferID string
}

const (
	maxCtrlQueueItems = 1024
	maxCtrlQueueBytes = 16 * 1024 * 1024
	maxFileQueueItems = 4096
	maxFileQueueBytes = 48 * 1024 * 1024
)

func (s *ActiveSession) isClosed() bool {
	s.closeMu.Lock()
	defer s.closeMu.Unlock()
	return s.closed
}

func (s *ActiveSession) sendDataChannel(raw []byte) {
	s.dcMu.RLock()
	dc := s.dc
	fileDC := s.fileDC
	s.dcMu.RUnlock()
	// Route bulky file/image transfer chunks over dedicated "file" DataChannel when available
	if fileDC != nil && fileDC.ReadyState() == webrtc.DataChannelStateOpen && isBulkTransferPayload(raw) {
		_ = fileDC.SendText(string(raw))
		return
	}
	if dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen {
		_ = dc.SendText(string(raw))
	}
}

func isBulkTransferPayload(raw []byte) bool {
	if !bytes.Contains(raw, []byte(`"remote_file_`)) && !bytes.Contains(raw, []byte(`"remote_image_`)) {
		return false
	}
	var hdr struct {
		Type string `json:"type"`
	}
	if json.Unmarshal(raw, &hdr) != nil {
		return false
	}
	// Keep small toast notices on the control channel so overflow notices are always delivered
	if hdr.Type == "remote_file_notice" {
		return false
	}
	return strings.HasPrefix(hdr.Type, "remote_file_") || strings.HasPrefix(hdr.Type, "remote_image_")
}

func (s *ActiveSession) sendFileDataChannel(raw []byte) {
	s.dcMu.RLock()
	dc := s.dc
	fileDC := s.fileDC
	s.dcMu.RUnlock()

	var ch *webrtc.DataChannel
	if fileDC != nil && fileDC.ReadyState() == webrtc.DataChannelStateOpen {
		ch = fileDC
	} else if dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen {
		ch = dc
	}
	if ch == nil {
		return
	}

	s.rateMu.Lock()
	isRelay := s.isRelay
	s.rateMu.Unlock()
	maxBuf := uint64(512 * 1024)
	if isRelay {
		maxBuf = 256 * 1024
	}
	for ch.ReadyState() == webrtc.DataChannelStateOpen && ch.BufferedAmount() > maxBuf {
		select {
		case <-s.stopMonitor:
			return
		case <-time.After(10 * time.Millisecond):
		}
	}
	if ch.ReadyState() == webrtc.DataChannelStateOpen {
		_ = ch.SendText(string(raw))
	}
}

func (s *ActiveSession) enqueueControlPayload(raw []byte) {
	if s.ctrlWakeCh == nil {
		return
	}
	s.ctrlQMu.Lock()
	for len(s.ctrlQueue) >= maxCtrlQueueItems || (len(s.ctrlQueue) > 0 && s.ctrlQBytes+len(raw) > maxCtrlQueueBytes) {
		dropped := s.ctrlQueue[0]
		s.ctrlQueue[0] = nil
		s.ctrlQueue = s.ctrlQueue[1:]
		s.ctrlQBytes -= len(dropped)
	}
	s.ctrlQueue = append(s.ctrlQueue, raw)
	s.ctrlQBytes += len(raw)
	s.ctrlQMu.Unlock()
	select {
	case s.ctrlWakeCh <- struct{}{}:
	default:
	}
}

func (s *ActiveSession) popControlPayload() ([]byte, bool) {
	s.ctrlQMu.Lock()
	defer s.ctrlQMu.Unlock()
	if len(s.ctrlQueue) == 0 {
		return nil, false
	}
	item := s.ctrlQueue[0]
	s.ctrlQueue[0] = nil
	s.ctrlQueue = s.ctrlQueue[1:]
	s.ctrlQBytes -= len(item)
	if len(s.ctrlQueue) == 0 {
		s.ctrlQueue = nil
		s.ctrlQBytes = 0
	}
	return item, true
}

func (s *ActiveSession) enqueueFilePayload(raw []byte) {
	if s.fileWakeCh == nil {
		return
	}
	var hdr struct {
		Type       string `json:"type"`
		TransferID string `json:"transfer_id"`
	}
	_ = json.Unmarshal(raw, &hdr)

	s.fileQMu.Lock()
	if s.fileDropActive {
		if hdr.Type == "remote_file_start" || hdr.Type == "remote_image_start" {
			s.fileDropActive = false
			s.fileDropTransferID = ""
		} else if s.fileDropTransferID == "" || hdr.TransferID == "" || hdr.TransferID == s.fileDropTransferID {
			if hdr.Type == "remote_file_end" || hdr.Type == "remote_image_end" {
				s.fileDropActive = false
				s.fileDropTransferID = ""
			}
			s.fileQMu.Unlock()
			return
		}
	}
	if len(s.fileQueue) >= maxFileQueueItems || s.fileQBytes+len(raw) > maxFileQueueBytes {
		// Drop the overflowing transfer without ever blocking stdout video/audio reader
		if hdr.TransferID != "" {
			kept := s.fileQueue[:0]
			newBytes := 0
			for _, it := range s.fileQueue {
				if it.transferID != hdr.TransferID {
					kept = append(kept, it)
					newBytes += len(it.raw)
				}
			}
			for i := len(kept); i < len(s.fileQueue); i++ {
				s.fileQueue[i] = queuedFileItem{}
			}
			s.fileQueue = kept
			s.fileQBytes = newBytes
		} else {
			s.fileQueue = nil
			s.fileQBytes = 0
		}
		if hdr.Type != "remote_file_end" && hdr.Type != "remote_image_end" {
			s.fileDropActive = true
			s.fileDropTransferID = hdr.TransferID
		}
		s.fileQMu.Unlock()
		log.Printf("[session] file outbound queue saturated; dropping transfer %q to protect A/V stream", hdr.TransferID)
		s.enqueueControlPayload([]byte(`{"type":"remote_file_notice","message":"网络拥塞，当前文件传输已取消，请稍后重试"}`))
		return
	}
	s.fileQueue = append(s.fileQueue, queuedFileItem{raw: raw, transferID: hdr.TransferID})
	s.fileQBytes += len(raw)
	s.fileQMu.Unlock()
	select {
	case s.fileWakeCh <- struct{}{}:
	default:
	}
}

func (s *ActiveSession) popFilePayload() ([]byte, bool) {
	s.fileQMu.Lock()
	defer s.fileQMu.Unlock()
	if len(s.fileQueue) == 0 {
		return nil, false
	}
	it := s.fileQueue[0]
	s.fileQueue[0] = queuedFileItem{}
	s.fileQueue = s.fileQueue[1:]
	s.fileQBytes -= len(it.raw)
	if len(s.fileQueue) == 0 {
		s.fileQueue = nil
		s.fileQBytes = 0
	}
	return it.raw, true
}

func (s *ActiveSession) enqueueDataChannel(raw []byte) {
	if s.isClosed() {
		return
	}
	if isBulkTransferPayload(raw) {
		s.enqueueFilePayload(raw)
		return
	}
	s.enqueueControlPayload(raw)
}

func (s *ActiveSession) sendHelper(raw []byte) {
	if len(raw) == 0 {
		return
	}
	var line []byte
	var buf bytes.Buffer
	if json.Compact(&buf, raw) == nil {
		line = buf.Bytes()
	} else {
		line = make([]byte, 0, len(raw))
		for _, b := range raw {
			if b != '\n' && b != '\r' {
				line = append(line, b)
			}
		}
	}
	if len(line) == 0 {
		return
	}
	s.stdinMu.Lock()
	defer s.stdinMu.Unlock()
	if s.stdin != nil {
		_, _ = s.stdin.Write(line)
		_, _ = s.stdin.Write([]byte("\n"))
	}
}

func (s *ActiveSession) handleInputMessage(raw []byte) {
	if len(raw) == 0 || s.isClosed() {
		return
	}
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return
	}
	if trimmed[0] == '{' {
		var ctrl struct {
			Type      string  `json:"type"`
			Kbps      int     `json:"kbps"`
			Seq       uint64  `json:"seq"`
			Mode      string  `json:"mode"`
			Fps       int     `json:"fps"`
			RttMs     float64 `json:"rttMs"`
			ID             string   `json:"id"`
			Text           string   `json:"text"`
			PhoneClipboard string   `json:"phone_clipboard"`
			ConfirmID      string   `json:"confirm_id"`
			Approved       bool     `json:"approved"`
			AnchorX        *float64 `json:"anchor_x"`
			AnchorY        *float64 `json:"anchor_y"`
			AnchorCropped  bool     `json:"anchor_cropped"`
		}
		if json.Unmarshal(trimmed, &ctrl) == nil {
			switch ctrl.Type {
			case "ai_command":
				if s.aiOp != nil {
					s.aiOp.startWithContext(ctrl.ID, ctrl.Text, ctrl.AnchorX, ctrl.AnchorY, ctrl.AnchorCropped, ctrl.PhoneClipboard)
				}
				return
			case "ai_steer":
				if s.aiOp != nil {
					s.aiOp.steerWithContext(ctrl.Text, ctrl.AnchorX, ctrl.AnchorY, ctrl.PhoneClipboard)
				}
				return
			case "ai_cancel":
				if s.aiOp != nil {
					s.aiOp.cancel("已停止 AI 操控")
				}
				return
			case "ai_confirm":
				if s.aiOp != nil {
					s.aiOp.resolveConfirm(ctrl.ConfirmID, ctrl.Approved)
				}
				return
			case "mouse_down", "key_down", "wheel", "text", "quick_action":
				if s.aiOp != nil && s.aiOp.isRunning() && !s.aiOp.isBackgroundAgent() {
					s.aiOp.cancel("已切换为手动操作")
				}
			case "quality":
				if ctrl.Kbps > 0 {
					s.handleClientQuality(ctrl.Kbps)
				}
				return
			case "net_metrics":
				if ctrl.RttMs > 0 {
					s.recordClientNetMetrics(ctrl.RttMs)
				}
				return
			case "keyframe":
				s.requestKeyframeThrottled(false, true)
				return
			case "mouse_move":
				if ctrl.Seq > 0 {
					s.pointerSeqMu.Lock()
					if ctrl.Seq < s.lastPointerSeq {
						s.pointerSeqMu.Unlock()
						return
					}
					s.lastPointerSeq = ctrl.Seq
					s.pointerSeqMu.Unlock()
				}
			case "display_mode":
				if ctrl.Mode != "" {
					s.updateDisplayMode(ctrl.Mode == "portrait" || ctrl.Mode == "slice")
				}
			case "set_fps":
				if ctrl.Fps > 0 {
					s.updateUserMaxFps(ctrl.Fps)
				}
			}
		}
	}
	s.sendHelper(trimmed)
}

func (s *ActiveSession) handleICERestart(offer webrtc.SessionDescription, sendWS func(SignalMessage)) error {
	if s.isClosed() || s.pc == nil {
		return fmt.Errorf("session closed")
	}
	st := s.pc.ConnectionState()
	if st == webrtc.PeerConnectionStateClosed || st == webrtc.PeerConnectionStateFailed {
		return fmt.Errorf("pc state %s cannot restart", st.String())
	}
	if err := s.pc.SetRemoteDescription(offer); err != nil {
		return err
	}
	answer, err := s.pc.CreateAnswer(nil)
	if err != nil {
		return err
	}
	if err := s.pc.SetLocalDescription(answer); err != nil {
		return err
	}
	ansPayload, _ := json.Marshal(answer)
	sendWS(SignalMessage{
		Type:       "answer",
		TargetID:   s.controllerID,
		SessionID:  s.sessionID,
		IceRestart: true,
		Payload:    ansPayload,
	})
	s.pointerSeqMu.Lock()
	s.lastPointerSeq = 0
	s.pointerSeqMu.Unlock()

	s.rateMu.Lock()
	s.pathKnown = false
	s.isRelay = false
	s.isWanP2P = false
	s.learnedCeilingKbps = 0
	s.congestionCapKbps = 0
	s.pacerHitCount = 0
	s.lastPacerHitAt = time.Time{}
	s.nackCountWindow = 0
	s.maxFracLostWindow = 0
	s.cleanTicks = 0
	s.fpsCleanTicks = 0
	s.probeTicks = 0
	s.connectedAt = time.Now()
	restartKbps := startDesktopKbps
	if s.isPortrait {
		restartKbps = startMobileKbps
	}
	needFlush := false
	if s.currentBitrateKbps > restartKbps {
		s.currentBitrateKbps = restartKbps
		s.lastSentRelayFlag = true
		s.hasSentQuality = true
		s.pendingQualityPayload = []byte(fmt.Sprintf(`{"type":"quality","kbps":%d,"relay":true}`, restartKbps))
		s.pendingQualityDirty = true
		needFlush = true
	}
	s.rateMu.Unlock()
	if needFlush {
		s.flushPendingQuality(false)
	}
	s.requestKeyframeThrottled(true, true)
	log.Printf("[session] completed seamless ICE restart for controller %s (capture-helper kept alive)", s.controllerID)
	return nil
}

func (s *ActiveSession) close() {
	s.closeMu.Lock()
	if s.closed {
		s.closeMu.Unlock()
		return
	}
	s.closed = true
	if s.stopMonitor != nil {
		close(s.stopMonitor)
	}
	aiOp := s.aiOp
	cmd := s.cmd
	cb := s.onClosed
	s.closeMu.Unlock()

	if aiOp != nil {
		aiOp.cancel("")
	}

	s.stdinMu.Lock()
	if s.stdin != nil {
		_ = s.stdin.Close()
		s.stdin = nil
	}
	s.stdinMu.Unlock()

	if cmd != nil && cmd.Process != nil {
		// Wait for stdout/stderr pipe readers to drain & finish BEFORE calling cmd.Wait() (os/exec contract)
		pipesDone := make(chan struct{})
		go func() {
			s.pipeWG.Wait()
			close(pipesDone)
		}()
		select {
		case <-pipesDone:
		case <-time.After(1500 * time.Millisecond):
			_ = cmd.Process.Signal(syscall.SIGTERM)
			select {
			case <-pipesDone:
			case <-time.After(800 * time.Millisecond):
				_ = cmd.Process.Kill()
				select {
				case <-pipesDone:
				case <-time.After(1 * time.Second):
				}
			}
		}
		_ = cmd.Wait()
	}

	if s.ctrlDone != nil {
		select {
		case <-s.ctrlDone:
		case <-time.After(300 * time.Millisecond):
		}
		if s.ctrlDrained.Load() {
			time.Sleep(30 * time.Millisecond)
		}
	}

	if s.pc != nil {
		_ = s.pc.Close()
	}
	log.Printf("[session] closed session for controller %s", s.controllerID)
	if cb != nil {
		cb(s)
	}
}

var httpClient = &http.Client{Timeout: 10 * time.Second}

func fetchICEServers(serverHTTP, pass, id, pairPassHash string, publicMode bool) ([]webrtc.ICEServer, string, time.Time, error) {
	u := fmt.Sprintf("%s/api/ice?id=%s", strings.TrimRight(serverHTTP, "/"), url.QueryEscape(id))
	if publicMode {
		u += "&public=1"
	}
	req, err := http.NewRequest(http.MethodGet, u, nil)
	if err != nil {
		return nil, "", time.Time{}, err
	}
	if publicMode {
		req.Header.Set("X-Pair-Pass-Hash", pairPassHash)
	} else {
		req.Header.Set("X-Remote-Pass", pass)
	}
	resp, err := httpClient.Do(req)
	if err != nil {
		return nil, "", time.Time{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, "", time.Time{}, fmt.Errorf("ice api status %d", resp.StatusCode)
	}
	var res ICEResponse
	if err := json.NewDecoder(resp.Body).Decode(&res); err != nil {
		return nil, "", time.Time{}, err
	}
	exp := time.Now().Add(8 * time.Hour)
	if res.ICEExpiresAt > 0 {
		// Refresh 3 hours before TURN credential expiry so long-running agents never hit expired credentials
		candidate := time.Unix(res.ICEExpiresAt, 0).Add(-3 * time.Hour)
		if candidate.After(time.Now().Add(5 * time.Minute)) {
			exp = candidate
		} else {
			exp = time.Now().Add(5 * time.Minute)
		}
	}
	return res.ICEServers, res.WSToken, exp, nil
}

func main() {
	hostCfg := loadOrCreateHostConfig()
	applyHostConfigEnv(hostCfg)

	defaultPass := os.Getenv("REMOTE_PASS")
	serverURL := flag.String("server", "", "Signaling server base URL (leave empty for zero-server LAN mode, or read from host-config.json)")
	password := flag.String("pass", defaultPass, "Self-hosted server password (or REMOTE_PASS env; empty = public device-code pairing)")
	deviceID := flag.String("id", "", "Unique device ID (defaults to persisted 9-digit pairing code)")
	deviceName := flag.String("name", "", "Display name")
	helperPath := flag.String("helper", "", "Path to capture-helper binary")
	lanPort := flag.Int("lan-port", -1, "Local LAN direct signaling port (0 to disable, -1 to use host-config.json)")
	managed := flag.Bool("managed", false, "Launched by myremote-menubar (do not spawn menubar again)")
	flag.Parse()

	if *deviceID == "" {
		*deviceID = hostCfg.DeviceID
	}
	if *deviceName == "" {
		*deviceName = hostCfg.DeviceName
	}
	if *serverURL == "" {
		*serverURL = strings.TrimSpace(hostCfg.SignalServer)
	}
	if *password == "" {
		*password = strings.TrimSpace(hostCfg.ServerPassword)
	}
	if *lanPort < 0 {
		*lanPort = hostCfg.LANPort
	}
	pairPassHash := computePairPassHash(*deviceID, hostCfg.PairPassword)
	publicMode := *serverURL != "" && (*password == "" || *password == "change-me-please")

	activeDevID.Store(*deviceID)
	activeSignal.Store(*serverURL)

	if *helperPath == "" {
		exe, _ := os.Executable()
		*helperPath = filepath.Join(filepath.Dir(exe), "capture-helper")
	}
	if _, err := os.Stat(*helperPath); err != nil {
		log.Fatalf("[agent] capture-helper not found at %s (build swift-helper first)", *helperPath)
	}

	log.Printf("[agent] starting %s | id=%s name=%s lanPort=%d server=%q publicMode=%v helper=%s",
		agentVersion, *deviceID, *deviceName, *lanPort, *serverURL, publicMode, *helperPath)

	// Keep Mac awake from idle sleep (display still sleeps normally) without wrapping parent TCC process
	var mbCmd *exec.Cmd
	if runtime.GOOS == "darwin" {
		caffCmd := exec.Command("/usr/bin/caffeinate", "-i", "-w", strconv.Itoa(os.Getpid()))
		if caffCmd.Start() == nil {
			go func() { _ = caffCmd.Wait() }()
		}
		if !*managed {
			if exe, err := os.Executable(); err == nil {
				menubarPath := filepath.Join(filepath.Dir(exe), "myremote-menubar")
				if _, err := os.Stat(menubarPath); err == nil {
					_ = exec.Command("pkill", "-u", strconv.Itoa(os.Getuid()), "-x", "myremote-menubar").Run()
					cmd := exec.Command(menubarPath, "--background")
					if cmd.Start() == nil {
						mbCmd = cmd
						go func() { _ = cmd.Wait() }()
					}
				}
			}
		}
	}
	defer func() {
		if mbCmd != nil && mbCmd.Process != nil {
			_ = mbCmd.Process.Signal(syscall.SIGTERM)
		}
	}()

	stopApp := make(chan struct{})
	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		sig := <-sigCh
		log.Printf("[agent] received %v, shutting down cleanly...", sig)
		close(stopApp)
	}()

	holder := &sessionHolder{}
	bridge := &wsBridge{}
	defer holder.closeActive()

	// Always start built-in LAN direct signaling server (zero cloud server required on same Wi-Fi / Tailscale)
	if *lanPort > 0 {
		if _, err := startLANSignalingServer(*lanPort, *deviceID, *deviceName, hostCfg.PairPassword, *helperPath, holder, stopApp); err != nil {
			log.Printf("[lan] warn: failed to start local LAN server: %v", err)
		}
	}

	// Periodic heartbeat to status.json even in pure LAN-only mode
	go func() {
		t := time.NewTicker(15 * time.Second)
		defer t.Stop()
		for {
			select {
			case <-stopApp:
				return
			case <-t.C:
				writeStatusFile(holder, *deviceName)
			}
		}
	}()

	writeStatusFile(holder, *deviceName)

	// If no cloud signaling server is configured, run cleanly in zero-server LAN direct mode
	if *serverURL == "" {
		log.Printf("[agent] running in zero-server LAN direct mode (port=%d). Configure signal_server to enable 5G/internet P2P.", lanBoundPort.Load())
		<-stopApp
		wsOnline.Store(false)
		holder.closeActive()
		writeStatusFile(holder, *deviceName)
		return
	}

	for {
		select {
		case <-stopApp:
			wsOnline.Store(false)
			holder.closeActive()
			writeStatusFile(holder, *deviceName)
			return
		default:
		}
		wsOnline.Store(false)
		writeStatusFile(holder, *deviceName)
		if err := runLoop(*serverURL, *password, *deviceID, *deviceName, *helperPath, pairPassHash, publicMode, holder, bridge, stopApp); err != nil {
			log.Printf("[agent] disconnected: %v (reconnecting in 3s...)", err)
		}
		wsOnline.Store(false)
		select {
		case <-stopApp:
			holder.closeActive()
			writeStatusFile(holder, *deviceName)
			return
		case <-time.After(3 * time.Second):
		}
	}
}

var (
	battPctRe     = regexp.MustCompile(`(\d+)%`)
	statusWriteMu sync.Mutex
	wsOnline      atomic.Bool
)

func myRemoteSupportDir() string {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return filepath.Join(os.TempDir(), fmt.Sprintf("myremote-%d", os.Getuid()))
	}
	if runtime.GOOS == "darwin" {
		return filepath.Join(home, "Library", "Application Support", "MyRemote")
	}
	return filepath.Join(home, ".config", "myremote")
}

func ensureSupportDir() (string, error) {
	dir := myRemoteSupportDir()
	if err := os.MkdirAll(dir, 0700); err != nil {
		return "", err
	}
	_ = os.Chmod(dir, 0700)
	return dir, nil
}

func pausedFilePath() string {
	return filepath.Join(myRemoteSupportDir(), "paused")
}

func readMacBattery() (int, bool) {
	if runtime.GOOS != "darwin" {
		return 0, false
	}
	out, err := exec.Command("/usr/bin/pmset", "-g", "batt").Output()
	if err != nil {
		return 0, false
	}
	s := string(out)
	m := battPctRe.FindStringSubmatch(s)
	pct := 0
	if len(m) >= 2 {
		pct, _ = strconv.Atoi(m[1])
	}
	charging := strings.Contains(s, "AC Power") || strings.Contains(s, "charging;") || strings.Contains(s, "charged;")
	return pct, charging
}

func isAgentPaused() bool {
	_, err := os.Stat(pausedFilePath())
	return err == nil
}

func writeStatusFile(holder *sessionHolder, name string) {
	pct, charging := readMacBattery()
	dir, err := ensureSupportDir()
	if err != nil {
		return
	}
	statusWriteMu.Lock()
	defer statusWriteMu.Unlock()

	inSession, codec := false, ""
	if holder != nil {
		inSession, codec = holder.status()
	}
	lanIPStr, _ := lanBoundIP.Load().(string)
	devIDStr, _ := activeDevID.Load().(string)
	sigStr, _ := activeSignal.Load().(string)
	st := map[string]any{
		"online":                wsOnline.Load(),
		"lan_port":              lanBoundPort.Load(),
		"lan_ip":                lanIPStr,
		"device_id":             devIDStr,
		"signal_server":         sigStr,
		"antigravity_installed": findAntigravityBinary() != "",
		"in_session":            inSession,
		"paused":                isAgentPaused(),
		"codec":                 codec,
		"version":               agentVersion,
		"name":                  name,
		"battery":               pct,
		"charging":              charging,
		"updated_at":            time.Now().Unix(),
	}
	b, err := json.Marshal(st)
	if err != nil {
		return
	}
	tmpFile, err := os.CreateTemp(dir, "status-*.tmp")
	if err != nil {
		return
	}
	tmpPath := tmpFile.Name()
	if _, err := tmpFile.Write(b); err != nil {
		_ = tmpFile.Close()
		_ = os.Remove(tmpPath)
		return
	}
	if err := tmpFile.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return
	}
	_ = os.Chmod(tmpPath, 0600)
	if err := os.Rename(tmpPath, filepath.Join(dir, "status.json")); err != nil {
		_ = os.Remove(tmpPath)
	}
}

func sessionIDMatches(sessID, msgID string) bool {
	return msgID == "" || sessID == "" || sessID == msgID
}

func handleIncomingSignal(
	msg SignalMessage,
	deviceName, helperPath string,
	holder *sessionHolder,
	sendSignal func(SignalMessage),
	getFreshICE func(bool) []webrtc.ICEServer,
) {
	onSessionClosed := func(closedSess *ActiveSession) {
		if holder.removeSession(closedSess) {
			go writeStatusFile(holder, deviceName)
		}
	}

	switch msg.Type {
	case "input_fallback":
		s := holder.findSession(msg.FromID, msg.SessionID)
		if s != nil && !s.isClosed() && len(msg.Payload) > 0 {
			s.handleInputMessage(msg.Payload)
		}

	case "offer":
		if isAgentPaused() {
			errPayload, _ := json.Marshal(map[string]string{"error": "被控端已暂停连接（可在 Mac 菜单栏恢复）"})
			sendSignal(SignalMessage{Type: "error", TargetID: msg.FromID, SessionID: msg.SessionID, Payload: errPayload})
			return
		}
		var offer webrtc.SessionDescription
		if err := json.Unmarshal(msg.Payload, &offer); err != nil {
			return
		}
		offer.SDP = stripBlockedCandidatesFromSDP(offer.SDP)

		// Seamless ICE Restart path (works for both primary and aux multi-monitor streams)
		if msg.IceRestart {
			cur := holder.findSession(msg.FromID, msg.SessionID)
			if cur != nil && !cur.isClosed() {
				if err := cur.handleICERestart(offer, sendSignal); err == nil {
					return
				} else {
					log.Printf("[agent] ICE restart failed (%v); notifying controller %s to rebuild cleanly", err, msg.FromID)
				}
			} else {
				log.Printf("[agent] orphaned ice_restart offer from %s (no matching active session) -> sending ice_restart_rejected", msg.FromID)
			}
			sendSignal(SignalMessage{
				Type:      "ice_restart_rejected",
				TargetID:  msg.FromID,
				SessionID: msg.SessionID,
			})
			return
		}

		hasHEVC := strings.Contains(strings.ToLower(offer.SDP), "h265/90000")
		wantHEVC := (strings.EqualFold(msg.Codec, "hevc") || hasHEVC) && hasHEVC
		if strings.EqualFold(msg.Codec, "h264") {
			wantHEVC = false
		}

		// Multi-Monitor Auxiliary Stream (opens a parallel hardware stream for Display 2/3 without taking over primary!)
		if msg.AuxStream {
			holder.mu.Lock()
			if holder.aux == nil {
				holder.aux = make(map[string]*ActiveSession)
			}
			oldAux := holder.aux[msg.FromID]
			delete(holder.aux, msg.FromID)
			auxCount := len(holder.aux)
			holder.mu.Unlock()
			if oldAux != nil {
				oldAux.close()
			}
			if auxCount >= 4 {
				errPayload, _ := json.Marshal(map[string]string{"error": "最多同时开启 4 个副屏窗口"})
				sendSignal(SignalMessage{Type: "error", TargetID: msg.FromID, SessionID: msg.SessionID, Payload: errPayload})
				return
			}
			freshICE := getFreshICE(true)
			sess, err := startSession(msg.FromID, msg.SessionID, offer, false, wantHEVC, msg.DisplayID, true, freshICE, helperPath, sendSignal, onSessionClosed)
			if err != nil {
				log.Printf("[agent] aux startSession(display=%d) error: %v", msg.DisplayID, err)
				errPayload, _ := json.Marshal(map[string]string{"error": fmt.Sprintf("启动副屏画面失败: %v", err)})
				sendSignal(SignalMessage{Type: "error", TargetID: msg.FromID, SessionID: msg.SessionID, Payload: errPayload})
				return
			}
			holder.mu.Lock()
			if sess.isClosed() {
				holder.mu.Unlock()
				return
			}
			if holder.aux == nil {
				holder.aux = make(map[string]*ActiveSession)
			}
			holder.aux[msg.FromID] = sess
			holder.mu.Unlock()
			log.Printf("[agent] aux multi-monitor stream active: controller=%s display_id=%d", msg.FromID, msg.DisplayID)
			go writeStatusFile(holder, deviceName)
			return
		}

		holder.mu.Lock()
		var old *ActiveSession
		var oldControllerID, oldSessionID string
		var oldAuxList []*ActiveSession
		if holder.cur != nil {
			old = holder.cur
			oldControllerID = old.controllerID
			oldSessionID = old.sessionID
			holder.cur = nil
		}
		if oldControllerID != "" && oldControllerID != msg.FromID {
			for k, a := range holder.aux {
				oldAuxList = append(oldAuxList, a)
				delete(holder.aux, k)
			}
		}
		holder.mu.Unlock()

		for _, a := range oldAuxList {
			a.close()
		}
		if old != nil {
			if oldControllerID != "" && oldControllerID != msg.FromID {
				old.sendDataChannel([]byte(`{"type":"local_takeover","reason":"taken_over"}`))
				sendSignal(SignalMessage{Type: "takeover", TargetID: oldControllerID, SessionID: oldSessionID})
				time.Sleep(40 * time.Millisecond)
			}
			old.close()
		}

		freshICE := getFreshICE(true)
		sess, err := startSession(msg.FromID, msg.SessionID, offer, msg.Portrait, wantHEVC, msg.DisplayID, false, freshICE, helperPath, sendSignal, onSessionClosed)
		if err != nil {
			log.Printf("[agent] startSession error: %v", err)
			errPayload, _ := json.Marshal(map[string]string{"error": fmt.Sprintf("启动远程画面失败: %v", err)})
			sendSignal(SignalMessage{
				Type:      "error",
				TargetID:  msg.FromID,
				SessionID: msg.SessionID,
				Payload:   errPayload,
			})
			go writeStatusFile(holder, deviceName)
		} else {
			holder.mu.Lock()
			if sess.isClosed() {
				holder.mu.Unlock()
				go writeStatusFile(holder, deviceName)
				return
			}
			if holder.cur == nil {
				holder.cur = sess
			} else {
				superseded := sess
				holder.mu.Unlock()
				superseded.close()
				return
			}
			holder.mu.Unlock()
			go writeStatusFile(holder, deviceName)
		}

	case "ice":
		var cand webrtc.ICECandidateInit
		if err := json.Unmarshal(msg.Payload, &cand); err != nil {
			return
		}
		if isBlockedCandidateString(cand.Candidate) {
			return
		}
		s := holder.findSession(msg.FromID, msg.SessionID)
		if s != nil && s.pc != nil {
			_ = s.pc.AddICECandidate(cand)
		}

	case "disconnect":
		holder.mu.Lock()
		var toClose *ActiveSession
		var auxToClose []*ActiveSession
		if holder.cur != nil && holder.cur.controllerID == msg.FromID && sessionIDMatches(holder.cur.sessionID, msg.SessionID) {
			toClose = holder.cur
			holder.cur = nil
			for k, a := range holder.aux {
				auxToClose = append(auxToClose, a)
				delete(holder.aux, k)
			}
		} else if a, ok := holder.aux[msg.FromID]; ok && sessionIDMatches(a.sessionID, msg.SessionID) {
			toClose = a
			delete(holder.aux, msg.FromID)
		}
		holder.mu.Unlock()
		for _, a := range auxToClose {
			a.close()
		}
		if toClose != nil {
			toClose.close()
			go writeStatusFile(holder, deviceName)
		}
	}
}

func runLoop(serverHTTP, pass, deviceID, deviceName, helperPath, pairPassHash string, publicMode bool, holder *sessionHolder, bridge *wsBridge, stopApp <-chan struct{}) error {
	iceServers, wsToken, iceRefreshAt, err := fetchICEServers(serverHTTP, pass, deviceID, pairPassHash, publicMode)
	if err != nil {
		return fmt.Errorf("fetch ICE: %w", err)
	}
	var (
		iceMu          sync.Mutex
		iceRefreshing  bool
		iceRefreshCond = sync.NewCond(&iceMu)
	)
	getFreshICE := func(allowStale bool) []webrtc.ICEServer {
		iceMu.Lock()
		for {
			needRefresh := len(iceServers) == 0 || time.Now().After(iceRefreshAt)
			if !needRefresh {
				out := make([]webrtc.ICEServer, len(iceServers))
				copy(out, iceServers)
				iceMu.Unlock()
				return out
			}
			if allowStale && len(iceServers) > 0 {
				out := make([]webrtc.ICEServer, len(iceServers))
				copy(out, iceServers)
				if !iceRefreshing {
					iceRefreshing = true
					go func() {
						fresh, _, nextExp, ferr := fetchICEServers(serverHTTP, pass, deviceID, pairPassHash, publicMode)
						iceMu.Lock()
						if ferr == nil && len(fresh) > 0 {
							iceServers = fresh
							iceRefreshAt = nextExp
							log.Printf("[agent] refreshed TURN/ICE credentials (next refresh %s)", nextExp.Format(time.RFC3339))
						} else if ferr != nil {
							log.Printf("[agent] warn: async ICE refresh failed, keeping cached servers: %v", ferr)
							iceRefreshAt = time.Now().Add(1 * time.Minute)
						}
						iceRefreshing = false
						iceRefreshCond.Broadcast()
						iceMu.Unlock()
					}()
				}
				iceMu.Unlock()
				return out
			}
			if iceRefreshing {
				iceRefreshCond.Wait()
				continue
			}
			iceRefreshing = true
			iceMu.Unlock()

			fresh, _, nextExp, ferr := fetchICEServers(serverHTTP, pass, deviceID, pairPassHash, publicMode)

			iceMu.Lock()
			if ferr == nil && len(fresh) > 0 {
				iceServers = fresh
				iceRefreshAt = nextExp
				log.Printf("[agent] refreshed TURN/ICE credentials (next refresh %s)", nextExp.Format(time.RFC3339))
			} else if ferr != nil {
				log.Printf("[agent] warn: ICE refresh failed, falling back to cached servers: %v", ferr)
				iceRefreshAt = time.Now().Add(1 * time.Minute)
			}
			iceRefreshing = false
			iceRefreshCond.Broadcast()
			out := make([]webrtc.ICEServer, len(iceServers))
			copy(out, iceServers)
			iceMu.Unlock()
			return out
		}
	}

	u, err := url.Parse(serverHTTP)
	if err != nil {
		return err
	}
	wsScheme := "ws"
	if u.Scheme == "https" || u.Scheme == "wss" {
		wsScheme = "wss"
	}
	basePath := strings.TrimRight(u.Path, "/")
	wsHeaders := http.Header{}
	wsURL := fmt.Sprintf("%s://%s%s/ws?role=agent&id=%s&name=%s&os=%s",
		wsScheme, u.Host, basePath,
		url.QueryEscape(deviceID),
		url.QueryEscape(deviceName),
		url.QueryEscape(runtime.GOOS),
	)
	if publicMode {
		wsURL += "&public=1"
	}
	if pairPassHash != "" {
		wsHeaders.Set("X-Pair-Pass-Hash", pairPassHash)
	}
	if !publicMode {
		if wsToken != "" {
			wsHeaders.Set("X-Remote-Token", wsToken)
		} else {
			wsHeaders.Set("X-Remote-Pass", pass)
		}
	}

	dialer := *websocket.DefaultDialer
	dialer.HandshakeTimeout = 10 * time.Second
	conn, _, err := dialer.Dial(wsURL, wsHeaders)
	if err != nil {
		return fmt.Errorf("ws dial: %w", err)
	}
	defer conn.Close()
	wsOnline.Store(true)
	defer wsOnline.Store(false)
	log.Printf("[agent] connected to signaling server: %s%s", u.Host, basePath)

	// Detect dead/half-open TCP connections quickly after Mac wake or network switch
	const wsReadTimeout = 35 * time.Second
	_ = conn.SetReadDeadline(time.Now().Add(wsReadTimeout))
	conn.SetPingHandler(func(appData string) error {
		_ = conn.SetReadDeadline(time.Now().Add(wsReadTimeout))
		return conn.WriteControl(websocket.PongMessage, []byte(appData), time.Now().Add(5*time.Second))
	})
	conn.SetPongHandler(func(string) error {
		_ = conn.SetReadDeadline(time.Now().Add(wsReadTimeout))
		return nil
	})

	var wsMu sync.Mutex
	sendWS := func(msg SignalMessage) {
		data, _ := json.Marshal(msg)
		wsMu.Lock()
		_ = conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
		err := conn.WriteMessage(websocket.TextMessage, data)
		wsMu.Unlock()
		if err != nil {
			_ = conn.Close()
		}
	}
	bridgeGen := bridge.set(sendWS)
	defer bridge.clear(bridgeGen)

	// Close WS immediately if app is shutting down
	stopLoop := make(chan struct{})
	defer close(stopLoop)
	go func() {
		select {
		case <-stopApp:
			_ = conn.Close()
		case <-stopLoop:
		}
	}()

	// Report initial version + MacBook battery telemetry & refresh every 60s
	sendMeta := func() {
		pct, charging := readMacBattery()
		payload, _ := json.Marshal(map[string]any{
			"name":     deviceName,
			"version":  agentVersion,
			"battery":  pct,
			"charging": charging,
		})
		sendWS(SignalMessage{Type: "agent_meta", Payload: payload})
		writeStatusFile(holder, deviceName)
	}
	sendMeta()

	// Keepalive ping + battery telemetry + periodic TURN credential refresh + immediate pause enforcement
	go func() {
		t := time.NewTicker(10 * time.Second)
		metaT := time.NewTicker(60 * time.Second)
		iceT := time.NewTicker(30 * time.Minute)
		pauseT := time.NewTicker(2 * time.Second)
		defer t.Stop()
		defer metaT.Stop()
		defer iceT.Stop()
		defer pauseT.Stop()
		for {
			select {
			case <-t.C:
				sendWS(SignalMessage{Type: "ping"})
			case <-metaT.C:
				sendMeta()
			case <-iceT.C:
				go func() { _ = getFreshICE(false) }()
			case <-pauseT.C:
				if isAgentPaused() {
					holder.mu.Lock()
					s := holder.cur
					holder.cur = nil
					holder.mu.Unlock()
					if s != nil {
						go func(sess *ActiveSession) {
							log.Printf("[agent] paused by user -> disconnecting active session %s", sess.controllerID)
							sess.sendDataChannel([]byte(`{"type":"local_takeover","reason":"paused"}`))
							time.Sleep(40 * time.Millisecond)
							sess.close()
							writeStatusFile(holder, deviceName)
						}(s)
					}
				}
			case <-stopLoop:
				return
			}
		}
	}()

	handleSignal := func(msg SignalMessage) {
		handleIncomingSignal(msg, deviceName, helperPath, holder, bridge.send, getFreshICE)
	}

	// Single serialized worker so signaling read loop NEVER blocks on offer/close/HTTP and always answers WS Ping in <1ms
	sigQueue := make(chan SignalMessage, 256)
	go func() {
		for {
			select {
			case <-stopLoop:
				return
			case msg := <-sigQueue:
				handleSignal(msg)
			}
		}
	}()

	for {
		_, raw, err := conn.ReadMessage()
		if err != nil {
			return err
		}
		_ = conn.SetReadDeadline(time.Now().Add(wsReadTimeout))
		var msg SignalMessage
		if err := json.Unmarshal(raw, &msg); err != nil {
			continue
		}
		if msg.Type == "pong" {
			continue
		}
		select {
		case sigQueue <- msg:
		case <-stopLoop:
			return nil
		default:
			log.Printf("[agent] warn: signaling queue full, dropping %s from %s", msg.Type, msg.FromID)
		}
	}
}

const playoutDelayExtURI = "http://www.webrtc.org/experiments/rtp-hdrext/playout-delay"

var playoutDelayZeroPayload = []byte{0x00, 0x00, 0x00} // 12-bit min=0ms, 12-bit max=0ms

type videoFrameItem struct {
	data  []byte
	durUs uint32
}

// isAnnexBKeyframe inspects Annex-B start codes to detect H.264 IDR/SPS or H.265 IDR/CRA/VPS frames.
func isAnnexBKeyframe(frame []byte, isHEVC bool) bool {
	n := len(frame)
	for i := 0; i+4 < n; i++ {
		if frame[i] == 0 && frame[i+1] == 0 {
			var nalIdx int
			if frame[i+2] == 1 {
				nalIdx = i + 3
			} else if frame[i+2] == 0 && frame[i+3] == 1 {
				nalIdx = i + 4
			} else {
				continue
			}
			if nalIdx >= n {
				break
			}
			b := frame[nalIdx]
			if isHEVC {
				nalType := (b >> 1) & 0x3F
				if nalType == 19 || nalType == 20 || nalType == 21 || nalType == 32 {
					return true
				}
			} else {
				nalType := b & 0x1F
				if nalType == 5 || nalType == 7 {
					return true
				}
			}
			i = nalIdx
		}
	}
	return false
}

// rtpBurstPacer smooths large video frames (IDR keyframes & scrolling bursts) so Pion never dumps
// 150-250 UDP packets in a 0.2ms microburst that overflows router/ISP queues and causes NACK storms,
// and stamps the standard WebRTC playout-delay(0,0) RTP header extension so iOS/Web receivers stay ultra-low-latency.
type rtpBurstPacer struct {
	interceptor.NoOp
	mu        sync.Mutex
	sess      *ActiveSession
	tokens    float64
	lastRefil time.Time
}

func (p *rtpBurstPacer) attachSession(s *ActiveSession) {
	p.mu.Lock()
	p.sess = s
	p.mu.Unlock()
}

func (p *rtpBurstPacer) pacingParams() (bytesPerSec float64, burstBytes float64, closed bool) {
	p.mu.Lock()
	s := p.sess
	p.mu.Unlock()
	if s == nil {
		return 2_500_000, 14_000, false
	}
	if s.isClosed() {
		return 100_000_000, 64_000, true
	}
	s.rateMu.Lock()
	kbps := s.currentBitrateKbps
	relay := !s.pathKnown || s.isRelay
	wan := s.isWanP2P
	s.rateMu.Unlock()
	if kbps < minBitrateKbps {
		kbps = minBitrateKbps
	}
	if relay {
		// Pace to 1.35x current ABR bitrate (capped at 4.8Mbps Lighthouse egress)
		// to absorb normal VideoToolbox 1.5-1.9x keyframe/scroll bursts without false backpressure spirals
		paceKbps := min(4800, max(750, int(float64(kbps)*1.35)))
		burst := 10_000.0
		if kbps < 1800 {
			burst = 4_800.0
		}
		return float64(paceKbps) * 1000.0 / 8.0, burst, false
	}
	if wan {
		// Smooth WAN P2P microbursts so full-screen window-drag P-frames never overflow residential router buffers & stall SCTP mouse drag packets!
		paceKbps := max(10000, min(20000, int(float64(kbps)*1.45)))
		return float64(paceKbps) * 1000.0 / 8.0, 12_000, false
	}
	// Clean LAN P2P: high ceiling, still smooths giant 300KB IDRs
	paceKbps := max(48000, int(float64(kbps)*2.5))
	return float64(paceKbps) * 1000.0 / 8.0, 24_000, false
}

func (p *rtpBurstPacer) BindLocalStream(info *interceptor.StreamInfo, writer interceptor.RTPWriter) interceptor.RTPWriter {
	if !strings.HasPrefix(strings.ToLower(info.MimeType), "video/") {
		return writer
	}
	log.Printf("[diag] BindLocalStream mime=%s pt=%d (playout-delay disabled)", info.MimeType, info.PayloadType)
	var rtpLogged atomic.Bool
	return interceptor.RTPWriterFunc(func(header *rtp.Header, payload []byte, attributes interceptor.Attributes) (int, error) {
		pktBytes := float64(len(payload) + 32)
		rateBps, burst, closed := p.pacingParams()
		if !closed && rateBps > 0 {
			var wait time.Duration
			now := time.Now()
			p.mu.Lock()
			if p.lastRefil.IsZero() {
				p.lastRefil = now
				p.tokens = burst
			} else {
				dt := now.Sub(p.lastRefil).Seconds()
				if dt > 0 {
					p.tokens += dt * rateBps
					if p.tokens > burst {
						p.tokens = burst
					}
					p.lastRefil = now
				}
			}
			p.tokens -= pktBytes
			// Clamp maximum token debt so giant IDRs never leave lingering multi-frame pacing debt behind,
			// while allowing up to 16ms inter-packet pacing so 600-1800kbps cellular links are genuinely paced!
			minTokens := -rateBps * 0.020
			if p.tokens < minTokens {
				p.tokens = minTokens
			}
			if p.tokens < 0 {
				deficit := -p.tokens
				wait = time.Duration(deficit / rateBps * float64(time.Second))
				if wait > 16*time.Millisecond {
					wait = 16 * time.Millisecond
				}
			}
			p.mu.Unlock()
			if wait >= 150*time.Microsecond {
				time.Sleep(wait)
			}
		}
		n, err := writer.Write(header, payload, attributes)
		if rtpLogged.CompareAndSwap(false, true) {
			log.Printf("[diag] first video RTP packet written: n=%d payload=%d seq=%d pt=%d ext=%v err=%v", n, len(payload), header.SequenceNumber, header.PayloadType, header.Extension, err)
		}
		return n, err
	})
}

type rtpBurstPacerFactory struct {
	pacer *rtpBurstPacer
}

func (f *rtpBurstPacerFactory) NewInterceptor(_ string) (interceptor.Interceptor, error) {
	return f.pacer, nil
}

func startSession(
	controllerID string,
	sessionID string,
	offer webrtc.SessionDescription,
	startPortrait bool,
	useHEVC bool,
	targetDisplayID uint32,
	isAux bool,
	iceServers []webrtc.ICEServer,
	helperPath string,
	sendWS func(SignalMessage),
	onClosed func(*ActiveSession),
) (*ActiveSession, error) {
	se := webrtc.SettingEngine{}
	if baseNet, err := stdnet.NewNet(); err == nil {
		se.SetNet(&bufferedUDPNet{Net: baseNet})
	}
	se.SetICETimeouts(5*time.Second, 12*time.Second, 1*time.Second)
	se.SetNetworkTypes([]webrtc.NetworkType{
		webrtc.NetworkTypeUDP4,
		webrtc.NetworkTypeUDP6,
		webrtc.NetworkTypeTCP4,
		webrtc.NetworkTypeTCP6,
	})
	// Exclude Tailscale (utun/100.64.0.0/10) & Clash Fake-IP (198.18.0.0/15) overlays so WebRTC never
	// prefers an overseas DERP tunnel (lax/tok) over domestic P2P or 4ms Shanghai TURN relay!
	se.SetInterfaceFilter(func(iface string) bool {
		return !isBlockedOverlayInterface(iface)
	})
	se.SetIPFilter(func(ip net.IP) bool {
		return !isBlockedOverlayIP(ip)
	})
	me := &webrtc.MediaEngine{}
	// Prefer H.264 High Profile (matching VideoToolbox H264_High_AutoLevel) before default Baseline
	_ = me.RegisterCodec(webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeH264,
			ClockRate:   90000,
			SDPFmtpLine: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=640032",
			RTCPFeedback: []webrtc.RTCPFeedback{
				{Type: "goog-remb"},
				{Type: "transport-cc"},
				{Type: "ccm", Parameter: "fir"},
				{Type: "nack"},
				{Type: "nack", Parameter: "pli"},
			},
		},
		PayloadType: 114,
	}, webrtc.RTPCodecTypeVideo)
	_ = me.RegisterCodec(webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeRTX,
			ClockRate:   90000,
			SDPFmtpLine: "apt=114",
		},
		PayloadType: 115,
	}, webrtc.RTPCodecTypeVideo)
	if err := me.RegisterDefaultCodecs(); err != nil {
		return nil, err
	}
	// Register H.265 (HEVC) hardware codec + RTX retransmission track alongside H.264
	_ = me.RegisterCodec(webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:  webrtc.MimeTypeH265,
			ClockRate: 90000,
			RTCPFeedback: []webrtc.RTCPFeedback{
				{Type: "goog-remb"},
				{Type: "transport-cc"},
				{Type: "ccm", Parameter: "fir"},
				{Type: "nack"},
				{Type: "nack", Parameter: "pli"},
			},
		},
		PayloadType: 126,
	}, webrtc.RTPCodecTypeVideo)
	_ = me.RegisterCodec(webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeRTX,
			ClockRate:   90000,
			SDPFmtpLine: "apt=126",
		},
		PayloadType: 124,
	}, webrtc.RTPCodecTypeVideo)
	// Note: Do NOT negotiate playout-delay(0,0) RTP header extension — on iOS libwebrtc + paced Relay/WAN links,
	// max_playout_delay=0ms can cause VCMTiming/RTCMTLVideoView to drop frames and render black!

	ir := &interceptor.Registry{}
	// Register pacer FIRST (innermost) so NACK Responder retransmissions also flow through the pacer
	// instead of blasting raw SRTP bursts that trigger cascading secondary packet loss!
	pacer := &rtpBurstPacer{}
	ir.Add(&rtpBurstPacerFactory{pacer: pacer})
	if err := webrtc.ConfigureNack(me, ir); err != nil {
		return nil, err
	}
	if err := webrtc.ConfigureRTCPReports(ir); err != nil {
		return nil, err
	}
	if err := webrtc.ConfigureTWCCHeaderExtensionSender(me, ir); err != nil {
		return nil, err
	}
	api := webrtc.NewAPI(
		webrtc.WithSettingEngine(se),
		webrtc.WithMediaEngine(me),
		webrtc.WithInterceptorRegistry(ir),
	)

	pc, err := api.NewPeerConnection(webrtc.Configuration{
		ICEServers: iceServers,
	})
	if err != nil {
		return nil, err
	}

	mimeType := webrtc.MimeTypeH264
	codecLabel := "H.264"
	var videoPayloader rtp.Payloader = &codecs.H264Payloader{}
	if useHEVC {
		mimeType = webrtc.MimeTypeH265
		codecLabel = "H.265"
		videoPayloader = &codecs.H265Payloader{}
	}
	videoTrack, err := webrtc.NewTrackLocalStaticRTP(
		webrtc.RTPCodecCapability{MimeType: mimeType},
		"video",
		"myremote-screen",
	)
	if err != nil {
		_ = pc.Close()
		return nil, err
	}
	videoPacketizer := rtp.NewPacketizer(1200, 0, 0, videoPayloader, rtp.NewRandomSequencer(), 90000)

	rtpSender, err := pc.AddTrack(videoTrack)
	if err != nil {
		_ = pc.Close()
		return nil, err
	}

	audioTrack, err := webrtc.NewTrackLocalStaticSample(
		webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2},
		"audio",
		"myremote-screen",
	)
	var audioSender *webrtc.RTPSender
	if err == nil {
		audioSender, _ = pc.AddTrack(audioTrack)
	}

	initKbps := startDesktopKbps
	if startPortrait {
		initKbps = startMobileKbps
	}
	sess := &ActiveSession{
		controllerID:        controllerID,
		sessionID:           sessionID,
		codecLabel:          codecLabel,
		isPortrait:          startPortrait,
		pc:                  pc,
		dcReady:             make(chan struct{}),
		ctrlWakeCh:          make(chan struct{}, 1),
		ctrlDone:            make(chan struct{}),
		fileWakeCh:          make(chan struct{}, 1),
		stopMonitor:         make(chan struct{}),
		onClosed:            onClosed,
		clientRequestedKbps: initKbps,
		currentBitrateKbps:  initKbps,
		currentAdaptiveFps:  30,
		awaitingKeyframe:    true,
	}
	sess.aiOp = newAIOperator(sess)
	pacer.attachSession(sess)

	// Dedicated ordered goroutine for outbound DataChannel control JSON:
	// waits for dcReady so early screen_locked is never dropped, and drains remaining items (e.g. local_takeover) before exit.
	go func() {
		defer close(sess.ctrlDone)
		select {
		case <-sess.dcReady:
		case <-sess.stopMonitor:
			return
		}
		drainRemaining := func() {
			for {
				raw, ok := sess.popControlPayload()
				if !ok {
					return
				}
				sess.ctrlDrained.Store(true)
				sess.sendDataChannel(raw)
			}
		}
		for {
			for {
				raw, ok := sess.popControlPayload()
				if !ok {
					break
				}
				sess.sendDataChannel(raw)
			}
			select {
			case <-sess.stopMonitor:
				drainRemaining()
				return
			case <-sess.ctrlWakeCh:
			}
		}
	}()

	// Dedicated backpressured goroutine for bulk file/image transfers over "file" DataChannel
	go func() {
		select {
		case <-sess.dcReady:
		case <-sess.stopMonitor:
			return
		}
		for {
			for {
				select {
				case <-sess.stopMonitor:
					return
				default:
				}
				raw, ok := sess.popFilePayload()
				if !ok {
					break
				}
				sess.sendFileDataChannel(raw)
			}
			select {
			case <-sess.stopMonitor:
				return
			case <-sess.fileWakeCh:
			}
		}
	}()

	// Receive input events over DataChannel ("input" reliable for clicks/keys/control, "pointer" unordered for mouse_move/wheel, "file" for bulk transfers)
	pc.OnDataChannel(func(dc *webrtc.DataChannel) {
		label := dc.Label()
		log.Printf("[session] DataChannel open: %s", label)
		switch label {
		case "pointer":
			// unordered high-frequency pointer/wheel channel
		case "file":
			sess.dcMu.Lock()
			sess.fileDC = dc
			sess.dcMu.Unlock()
			dc.OnOpen(func() {
				select {
				case sess.fileWakeCh <- struct{}{}:
				default:
				}
			})
		default:
			sess.dcMu.Lock()
			sess.dc = dc
			sess.dcMu.Unlock()
			if dc.ReadyState() == webrtc.DataChannelStateOpen {
				sess.detectICEPath()
				sess.markDataChannelOpen()
			}
			dc.OnOpen(func() {
				sess.detectICEPath()
				sess.markDataChannelOpen()
			})
		}
		dc.OnMessage(func(msg webrtc.DataChannelMessage) {
			sess.handleInputMessage(msg.Data)
		})
	})

	pc.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c == nil {
			return
		}
		j := c.ToJSON()
		if isBlockedCandidateString(j.Candidate) {
			return
		}
		payload, _ := json.Marshal(j)
		sendWS(SignalMessage{
			Type:      "ice",
			TargetID:  controllerID,
			SessionID: sessionID,
			Payload:   payload,
		})
	})

	// Decoupled video sender goroutine so RTP burst pacing NEVER blocks stdout reading, 20ms Opus audio, or DataChannel control JSON!
	videoCh := make(chan videoFrameItem, 10)
	drainVideoQueue := func() {
		for {
			select {
			case <-videoCh:
			default:
				return
			}
		}
	}
	sess.kfMu.Lock()
	sess.replayKfFn = func() {
		if sess.isClosed() || pc.ConnectionState() != webrtc.PeerConnectionStateConnected {
			return
		}
		sess.kfMu.Lock()
		if sess.videoChClosed || len(sess.lastKeyframe) == 0 {
			sess.kfMu.Unlock()
			return
		}
		kfCopy := make([]byte, len(sess.lastKeyframe))
		copy(kfCopy, sess.lastKeyframe)
		durUs := sess.lastKeyframeDur
		if durUs == 0 {
			durUs = 33333
		}
		drainVideoQueue()
		sess.awaitingKeyframe = false
		select {
		case videoCh <- videoFrameItem{data: kfCopy, durUs: durUs}:
		default:
		}
		sess.kfMu.Unlock()
	}
	sess.kfMu.Unlock()

	pc.OnICEConnectionStateChange(func(state webrtc.ICEConnectionState) {
		log.Printf("[session] ICE state: %s", state.String())
		if state == webrtc.ICEConnectionStateDisconnected {
			sess.rateMu.Lock()
			sess.pendingKeyframeReq = false
			sess.rateMu.Unlock()
		}
	})
	pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		log.Printf("[session] PeerConnection state: %s", state.String())
		if state == webrtc.PeerConnectionStateConnected {
			sess.rateMu.Lock()
			if sess.connectedAt.IsZero() {
				sess.connectedAt = time.Now()
			}
			sess.rateMu.Unlock()
			sess.detectICEPath()
			sess.triggerReplayCachedKeyframe()
			sess.requestKeyframeThrottled(true, false)
			// Conditional safety replay at +350ms ONLY if no live frame has been delivered yet or stream is idle,
			// avoiding mid-motion queue flush & reference-chain flashback!
			go func() {
				select {
				case <-time.After(350 * time.Millisecond):
					if !sess.isClosed() && pc.ConnectionState() == webrtc.PeerConnectionStateConnected {
						sess.kfMu.Lock()
						needSafety := !sess.sentVideoLogged || (!sess.lastVideoAt.IsZero() && time.Since(sess.lastVideoAt) > 300*time.Millisecond)
						sess.kfMu.Unlock()
						if needSafety {
							sess.triggerReplayCachedKeyframe()
						}
					}
				case <-sess.stopMonitor:
				}
			}()
		} else if state == webrtc.PeerConnectionStateFailed || state == webrtc.PeerConnectionStateClosed {
			go sess.close()
		}
	})

	failAndClose := func(err error) (*ActiveSession, error) {
		sess.closeMu.Lock()
		sess.onClosed = nil
		sess.closeMu.Unlock()
		sess.close()
		return nil, err
	}

	// Validate SDP offer & generate local answer BEFORE spawning capture-helper so malformed offers never leak helper processes
	if err := pc.SetRemoteDescription(offer); err != nil {
		return failAndClose(err)
	}
	answer, err := pc.CreateAnswer(nil)
	if err != nil {
		return failAndClose(err)
	}
	if err := pc.SetLocalDescription(answer); err != nil {
		return failAndClose(err)
	}

	var helperArgs []string
	if startPortrait && !isAux {
		helperArgs = append(helperArgs, "--portrait")
	}
	if useHEVC {
		helperArgs = append(helperArgs, "--hevc")
	}
	if targetDisplayID > 0 {
		helperArgs = append(helperArgs, "--display-id", strconv.FormatUint(uint64(targetDisplayID), 10))
	}
	if isAux {
		helperArgs = append(helperArgs, "--aux")
	}
	cmd := exec.Command(helperPath, helperArgs...)
	stdinPipe, err := cmd.StdinPipe()
	if err != nil {
		return failAndClose(err)
	}
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		return failAndClose(err)
	}
	stderrPipe, err := cmd.StderrPipe()
	if err != nil {
		return failAndClose(err)
	}

	sess.closeMu.Lock()
	if sess.closed {
		sess.closeMu.Unlock()
		return nil, fmt.Errorf("session closed during startup")
	}
	if err := cmd.Start(); err != nil {
		sess.closeMu.Unlock()
		return failAndClose(fmt.Errorf("start capture-helper: %w", err))
	}
	sess.cmd = cmd
	sess.stdinMu.Lock()
	sess.stdin = stdinPipe
	sess.stdinMu.Unlock()
	sess.pipeWG.Add(2) // tracked for stderr + stdout readers before releasing closeMu
	sess.closeMu.Unlock()

	// Align capture-helper initial bitrate immediately so first IDR matches Go slow-start budget
	sess.sendHelper([]byte(fmt.Sprintf(`{"type":"quality","kbps":%d,"relay":true}`, initKbps)))

	// Drain audio RTCP packets so Pion's interceptor buffers never fill up
	if audioSender != nil {
		go func() {
			abuf := make([]byte, 1500)
			for {
				if _, _, err := audioSender.Read(abuf); err != nil {
					return
				}
			}
		}()
	}

	// 1s sender-side congestion control + active ICE path (Relay vs P2P) monitor
	go func() {
		t := time.NewTicker(1 * time.Second)
		defer t.Stop()
		for {
			select {
			case <-t.C:
				sess.runCongestionTick()
			case <-sess.stopMonitor:
				return
			}
		}
	}()

	// Log helper stderr using bufio.Reader until EOF (never stops on >64KB lines, never wedges child pipe)
	go func() {
		defer sess.pipeWG.Done()
		r := bufio.NewReaderSize(stderrPipe, 16*1024)
		const maxLogLine = 4096
		var lineBuf []byte
		truncated := false
		for {
			chunk, isPrefix, err := r.ReadLine()
			if len(chunk) > 0 {
				if len(lineBuf) < maxLogLine {
					remain := maxLogLine - len(lineBuf)
					if len(chunk) > remain {
						lineBuf = append(lineBuf, chunk[:remain]...)
						truncated = true
					} else {
						lineBuf = append(lineBuf, chunk...)
					}
				} else {
					truncated = true
				}
			}
			if !isPrefix {
				if len(lineBuf) > 0 {
					if truncated {
						log.Printf("%s... [truncated]", string(lineBuf))
					} else {
						log.Println(string(lineBuf))
					}
					lineBuf = lineBuf[:0]
					truncated = false
				}
			}
			if err != nil {
				if len(lineBuf) > 0 {
					if truncated {
						log.Printf("%s... [truncated]", string(lineBuf))
					} else {
						log.Println(string(lineBuf))
					}
				}
				return
			}
		}
	}()

	// Handle RTCP feedback (PLI/FIR keyframe throttled + ReceiverReport/NACK/REMB sender-side congestion control)
	go func() {
		buf := make([]byte, 1500)
		pliLogs := 0
		rrLogs := 0
		for {
			n, _, rtcpErr := rtpSender.Read(buf)
			if rtcpErr != nil {
				return
			}
			pkts, err := rtcp.Unmarshal(buf[:n])
			if err != nil {
				continue
			}
			for _, p := range pkts {
				switch pkt := p.(type) {
				case *rtcp.PictureLossIndication, *rtcp.FullIntraRequest:
					if pliLogs < 6 {
						pliLogs++
						log.Printf("[diag] RTCP PLI/FIR #%d received from client", pliLogs)
					}
					sess.requestKeyframeThrottled(false, true)
				case *rtcp.ReceiverReport:
					var maxFrac uint8
					var totalLost uint32
					var lastSeq uint32
					for _, rr := range pkt.Reports {
						if rr.FractionLost > maxFrac {
							maxFrac = rr.FractionLost
						}
						totalLost += rr.TotalLost
						lastSeq = rr.LastSequenceNumber
					}
					if rrLogs < 4 {
						rrLogs++
						log.Printf("[diag] RTCP RR #%d reports=%d lastSeq=%d totalLost=%d fracLost=%d", rrLogs, len(pkt.Reports), lastSeq, totalLost, maxFrac)
					}
					sess.recordRTCPFeedback(maxFrac, 0, 0)
				case *rtcp.TransportLayerNack:
					totalLostPkts := 0
					for _, np := range pkt.Nacks {
						totalLostPkts += len(np.PacketList())
					}
					sess.recordRTCPFeedback(0, totalLostPkts, 0)
				case *rtcp.ReceiverEstimatedMaximumBitrate:
					sess.recordRTCPFeedback(0, 0, pkt.Bitrate)
				}
			}
		}
	}()

	go func() {
		streamStart := time.Now()
		baseTS := uint32(streamStart.UnixNano() & 0xFFFFFFFF)
		var lastTS uint32
		hasLastTS := false
		for {
			select {
			case <-sess.stopMonitor:
				return
			case item, ok := <-videoCh:
				if !ok {
					return
				}
				if pc.ConnectionState() != webrtc.PeerConnectionStateConnected {
					continue
				}
				// Compute overflow-safe monotonic 90kHz wall-clock RTP timestamp (splits sec/ns to avoid 28.47h int64 overflow)
				d := time.Since(streamStart)
				if d < 0 {
					d = 0
				}
				secs := uint64(d / time.Second)
				remNs := uint64(d % time.Second)
				elapsed90k := uint32(secs*90000 + (remNs*90000)/1_000_000_000)
				frameTS := baseTS + elapsed90k
				if hasLastTS && int32(frameTS-lastTS) <= 0 {
					frameTS = lastTS + 90 // >= 1ms monotonic step for back-to-back or wrap-safe frames
				}
				lastTS = frameTS
				hasLastTS = true

				packets := videoPacketizer.Packetize(item.data, 0)
				var writeErr error
				for _, pkt := range packets {
					pkt.Timestamp = frameTS
					if err := videoTrack.WriteRTP(pkt); err != nil {
						writeErr = err
						break
					}
				}
				if writeErr == nil && len(packets) > 0 {
					sess.kfMu.Lock()
					firstSent := !sess.sentVideoLogged
					if firstSent {
						sess.sentVideoLogged = true
					}
					sess.kfMu.Unlock()
					if firstSent {
						log.Printf("[session] sent first video frame to WebRTC (%d bytes, %d RTP pkts)", len(item.data), len(packets))
					}
				}
			}
		}
	}()

	// Stream Annex-B H.264/H.265 frames, 20ms Opus audio & control JSON from capture-helper stdout -> WebRTC tracks
	go func() {
		defer sess.pipeWG.Done()
		defer func() {
			sess.kfMu.Lock()
			sess.videoChClosed = true
			close(videoCh)
			sess.kfMu.Unlock()
		}()
		reader := bufio.NewReaderSize(stdoutPipe, 256*1024)
		header := make([]byte, 8)
		frameBuf := make([]byte, 512*1024)
		for {
			if _, err := io.ReadFull(reader, header); err != nil {
				go sess.close()
				return
			}
			frameLen := binary.BigEndian.Uint32(header[0:4])
			durUs := binary.BigEndian.Uint32(header[4:8])
			if frameLen == 0 {
				continue
			}
			if frameLen > 16*1024*1024 {
				log.Printf("[session] invalid capture-helper frameLen=%d; draining stdout and closing corrupted stream", frameLen)
				go sess.close()
				_, _ = io.Copy(io.Discard, reader)
				return
			}
			if int(frameLen) > cap(frameBuf) {
				frameBuf = make([]byte, frameLen)
			}
			frame := frameBuf[:frameLen]
			if _, err := io.ReadFull(reader, frame); err != nil {
				go sess.close()
				return
			}
			if durUs == 0xFFFFFFFF {
				// Control JSON message from capture-helper -> consume internal AI snapshots locally, forward the rest asynchronously!
				ctrlCopy := append([]byte(nil), frame...)
				if sess.aiOp != nil && sess.aiOp.deliverSnapshot(ctrlCopy) {
					continue
				}
				sess.enqueueDataChannel(ctrlCopy)
				continue
			}
			if durUs == 0xFFFFFFFE {
				// 20ms Opus audio packet from AudioToolbox -> WebRTC audio track (zero pacing block!)
				if audioTrack != nil && pc.ConnectionState() == webrtc.PeerConnectionStateConnected {
					audioCopy := append([]byte(nil), frame...)
					_ = audioTrack.WriteSample(media.Sample{
						Data:     audioCopy,
						Duration: 20 * time.Millisecond,
					})
				}
				continue
			}
			isKey := isAnnexBKeyframe(frame, useHEVC)
			if isKey {
				// ALWAYS cache the latest IDR keyframe even before PeerConnection reaches Connected!
				sess.storeKeyframe(frame, durUs)
			}
			// Do not flood disconnected/connecting TURN sockets with video packets
			if st := pc.ConnectionState(); st != webrtc.PeerConnectionStateConnected {
				continue
			}
			sess.kfMu.Lock()
			sess.lastVideoAt = time.Now()
			if isKey {
				// Keyframe preempts any stale backlog so display snaps straight to live frame
				drainVideoQueue()
				sess.awaitingKeyframe = false
			} else if sess.awaitingKeyframe {
				// Never send orphaned P-frames before an IDR keyframe has been delivered
				sess.kfMu.Unlock()
				continue
			}
			frameCopy := make([]byte, len(frame))
			copy(frameCopy, frame)
			item := videoFrameItem{data: frameCopy, durUs: durUs}
			needKf := false
			if !sess.videoChClosed {
				select {
				case videoCh <- item:
				default:
					if isKey {
						drainVideoQueue()
						select {
						case videoCh <- item:
						default:
						}
					} else {
						// Pacer queue saturated: flush backlog, gently step down bitrate to break IDR-pacer spiral,
						// and force a clean IDR request (bypassing 1.5s throttle so screen never freezes!).
						drainVideoQueue()
						sess.awaitingKeyframe = true
						needKf = true
					}
				}
			}
			sess.kfMu.Unlock()
			if needKf {
				sess.rateMu.Lock()
				nextCap := max(minBitrateKbps, int(float64(sess.currentBitrateKbps)*0.82))
				if sess.congestionCapKbps == 0 || nextCap < sess.congestionCapKbps {
					sess.congestionCapKbps = nextCap
				}
				if sess.learnedCeilingKbps == 0 {
					sess.learnedCeilingKbps = max(minBitrateKbps, int(float64(sess.currentBitrateKbps)*0.90))
				} else {
					sess.learnedCeilingKbps = max(minBitrateKbps, min(sess.learnedCeilingKbps, nextCap))
				}
				sess.learnedCeilingAt = time.Now()
				sess.pacerHitCount++
				sess.lastPacerHitAt = time.Now()
				sess.probeTicks = 0
				sess.cleanTicks = 0
				sess.fpsCleanTicks = 0
				qualityNeedKf := sess.applyEffectiveBitrateLocked("pacer_backpressure", 0)
				sess.rateMu.Unlock()
				sess.flushPendingQuality(qualityNeedKf)
				if !sess.requestKeyframeThrottled(true, false) {
					sess.rateMu.Lock()
					sess.pendingKeyframeReq = true
					sess.rateMu.Unlock()
				}
			}
		}
	}()

	ansPayload, _ := json.Marshal(answer)
	sendWS(SignalMessage{
		Type:      "answer",
		TargetID:  controllerID,
		SessionID: sessionID,
		Payload:   ansPayload,
	})

	log.Printf("[session] started WebRTC stream (%s) for controller %s", codecLabel, controllerID)
	return sess, nil
}
