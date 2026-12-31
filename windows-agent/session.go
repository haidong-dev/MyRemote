package main

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"sync"
	"time"

	"github.com/pion/interceptor"
	"github.com/pion/rtcp"
	"github.com/pion/webrtc/v4"
	"github.com/pion/webrtc/v4/pkg/media"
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

type SessionHolder struct {
	mu      sync.Mutex
	current *ActiveSession
	encoder string
	fps     int
}

func newSessionHolder(encoder string, fps int) *SessionHolder {
	if fps <= 0 {
		fps = 60
	}
	return &SessionHolder{encoder: encoder, fps: fps}
}

func (h *SessionHolder) Status() (bool, string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.current == nil {
		return false, ""
	}
	return true, "H.264 (" + h.current.encoderLabel + ")"
}

func (h *SessionHolder) HandleOffer(msg SignalMessage, iceServers []webrtc.ICEServer, sendSignal func(SignalMessage)) {
	var offer webrtc.SessionDescription
	if err := json.Unmarshal(msg.Payload, &offer); err != nil {
		log.Printf("[webrtc] bad offer JSON: %v", err)
		return
	}

	h.mu.Lock()
	// Handle in-place ICE restart on existing session if controller & session match
	if msg.IceRestart && h.current != nil && h.current.controllerID == msg.FromID &&
		(msg.SessionID == "" || h.current.sessionID == msg.SessionID) {
		sess := h.current
		h.mu.Unlock()
		if err := sess.handleICERestart(offer, sendSignal); err != nil {
			log.Printf("[webrtc] ICE restart failed, recreating session: %v", err)
		} else {
			return
		}
		h.mu.Lock()
	}

	prev := h.current
	h.current = nil
	enc := h.encoder
	fps := h.fps
	h.mu.Unlock()

	if prev != nil {
		prev.Close()
	}

	sess, err := startActiveSession(msg, offer, iceServers, enc, fps, sendSignal, func(closed *ActiveSession) {
		h.mu.Lock()
		if h.current == closed {
			h.current = nil
		}
		h.mu.Unlock()
	})
	if err != nil {
		log.Printf("[webrtc] start session failed: %v", err)
		return
	}

	h.mu.Lock()
	h.current = sess
	h.mu.Unlock()
}

func (h *SessionHolder) HandleCandidate(msg SignalMessage) {
	h.mu.Lock()
	sess := h.current
	h.mu.Unlock()
	if sess == nil {
		return
	}
	if msg.FromID != "" && sess.controllerID != "" && msg.FromID != sess.controllerID {
		return
	}
	var cand webrtc.ICECandidateInit
	if err := json.Unmarshal(msg.Payload, &cand); err != nil {
		return
	}
	_ = sess.pc.AddICECandidate(cand)
}

func (h *SessionHolder) HandleDisconnect(fromID string) {
	h.mu.Lock()
	sess := h.current
	if sess != nil && (fromID == "" || sess.controllerID == fromID) {
		h.current = nil
	} else {
		sess = nil
	}
	h.mu.Unlock()
	if sess != nil {
		sess.Close()
	}
}

func (h *SessionHolder) CloseAll() {
	h.HandleDisconnect("")
}

type ActiveSession struct {
	controllerID string
	sessionID    string
	encoderLabel string
	preferredEnc string

	pc         *webrtc.PeerConnection
	videoTrack *webrtc.TrackLocalStaticSample
	dcMu       sync.RWMutex
	dc         *webrtc.DataChannel

	stateMu        sync.Mutex
	activeDisplay  DisplayInfo
	displays       []DisplayInfo
	fps            int
	bitrateKbps    int
	maxWidth       int
	capCancel      context.CancelFunc
	capGen         uint64
	lastKeyframe   []byte
	lastKeyframeAt time.Time

	closeOnce sync.Once
	stopCh    chan struct{}
	onClosed  func(*ActiveSession)
}

func startActiveSession(
	msg SignalMessage,
	offer webrtc.SessionDescription,
	iceServers []webrtc.ICEServer,
	preferredEnc string,
	defaultFPS int,
	sendSignal func(SignalMessage),
	onClosed func(*ActiveSession),
) (*ActiveSession, error) {
	me := &webrtc.MediaEngine{}
	if err := me.RegisterCodec(webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeH264,
			ClockRate:   90000,
			SDPFmtpLine: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f",
			RTCPFeedback: []webrtc.RTCPFeedback{
				{Type: "goog-remb"},
				{Type: "nack"},
				{Type: "nack", Parameter: "pli"},
				{Type: "ccm", Parameter: "fir"},
			},
		},
		PayloadType: 96,
	}, webrtc.RTPCodecTypeVideo); err != nil {
		return nil, err
	}

	ir := &interceptor.Registry{}
	if err := webrtc.RegisterDefaultInterceptors(me, ir); err != nil {
		return nil, err
	}
	api := webrtc.NewAPI(webrtc.WithMediaEngine(me), webrtc.WithInterceptorRegistry(ir))

	if len(iceServers) == 0 {
		iceServers = []webrtc.ICEServer{{URLs: []string{"stun:stun.l.google.com:19302"}}}
	}
	pc, err := api.NewPeerConnection(webrtc.Configuration{ICEServers: iceServers})
	if err != nil {
		return nil, err
	}

	videoTrack, err := webrtc.NewTrackLocalStaticSample(
		webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeH264,
			ClockRate:   90000,
			SDPFmtpLine: "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f",
		},
		"video",
		"myremote-win",
	)
	if err != nil {
		_ = pc.Close()
		return nil, err
	}

	sender, err := pc.AddTrack(videoTrack)
	if err != nil {
		_ = pc.Close()
		return nil, err
	}

	displays := enumerateDisplays(msg.DisplayID)
	activeMon := displays[0]
	for _, d := range displays {
		if d.Active {
			activeMon = d
			break
		}
	}

	encInfo := detectWindowsEncoder(preferredEnc)
	encLabel := encInfo.Encoder
	if encLabel == "" {
		encLabel = "x264"
	}

	initFPS := defaultFPS
	if initFPS <= 0 || initFPS > 60 {
		initFPS = 60
	}
	initKbps := 6000
	if msg.Portrait {
		initKbps = 3200
	}

	sess := &ActiveSession{
		controllerID:  msg.FromID,
		sessionID:     msg.SessionID,
		encoderLabel:  encLabel,
		preferredEnc:  preferredEnc,
		pc:            pc,
		videoTrack:    videoTrack,
		displays:      displays,
		activeDisplay: activeMon,
		fps:           initFPS,
		bitrateKbps:   initKbps,
		maxWidth:      1920,
		stopCh:        make(chan struct{}),
		onClosed:      onClosed,
	}

	// Read incoming RTCP packets (PLI / FIR keyframe requests)
	go func() {
		rtcpBuf := make([]byte, 1500)
		for {
			n, _, rErr := sender.Read(rtcpBuf)
			if rErr != nil {
				return
			}
			pkts, err := rtcp.Unmarshal(rtcpBuf[:n])
			if err != nil {
				continue
			}
			for _, p := range pkts {
				switch p.(type) {
				case *rtcp.PictureLossIndication, *rtcp.FullIntraRequest:
					sess.replayCachedKeyframe()
				}
			}
		}
	}()

	pc.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c == nil {
			return
		}
		payload, err := json.Marshal(c.ToJSON())
		if err != nil {
			return
		}
		sendSignal(SignalMessage{
			Type:      "candidate",
			TargetID:  sess.controllerID,
			SessionID: sess.sessionID,
			Payload:   payload,
		})
	})

	pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		log.Printf("[webrtc] controller=%s state=%s", sess.controllerID, state.String())
		if state == webrtc.PeerConnectionStateFailed || state == webrtc.PeerConnectionStateClosed {
			sess.Close()
		}
	})

	pc.OnDataChannel(func(dc *webrtc.DataChannel) {
		if dc.Label() != "input" {
			return
		}
		sess.dcMu.Lock()
		sess.dc = dc
		sess.dcMu.Unlock()

		dc.OnOpen(func() {
			log.Printf("[dc] input channel open for controller=%s", sess.controllerID)
			sess.sendDisplayList()
			sess.sendJSON(map[string]any{
				"type":  "host_info",
				"os":    "windows",
				"codec": "H.264",
			})
		})
		dc.OnMessage(func(m webrtc.DataChannelMessage) {
			sess.handleDataMessage(m.Data)
		})
	})

	if err := pc.SetRemoteDescription(offer); err != nil {
		_ = pc.Close()
		return nil, fmt.Errorf("set remote desc: %w", err)
	}
	answer, err := pc.CreateAnswer(nil)
	if err != nil {
		_ = pc.Close()
		return nil, fmt.Errorf("create answer: %w", err)
	}
	if err := pc.SetLocalDescription(answer); err != nil {
		_ = pc.Close()
		return nil, fmt.Errorf("set local desc: %w", err)
	}

	ansPayload, err := json.Marshal(answer)
	if err != nil {
		_ = pc.Close()
		return nil, err
	}
	sendSignal(SignalMessage{
		Type:      "answer",
		TargetID:  sess.controllerID,
		SessionID: sess.sessionID,
		Codec:     "h264",
		Payload:   ansPayload,
	})

	sess.restartCapture()
	return sess, nil
}

func (s *ActiveSession) handleICERestart(offer webrtc.SessionDescription, sendSignal func(SignalMessage)) error {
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
	payload, err := json.Marshal(answer)
	if err != nil {
		return err
	}
	sendSignal(SignalMessage{
		Type:      "answer",
		TargetID:  s.controllerID,
		SessionID: s.sessionID,
		Codec:     "h264",
		Payload:   payload,
	})
	s.replayCachedKeyframe()
	return nil
}

func (s *ActiveSession) restartCapture() {
	s.stateMu.Lock()
	if s.capCancel != nil {
		s.capCancel()
	}
	ctx, cancel := context.WithCancel(context.Background())
	s.capCancel = cancel
	s.capGen++
	gen := s.capGen
	mon := s.activeDisplay
	fps := s.fps
	kbps := s.bitrateKbps
	maxW := s.maxWidth
	pref := s.preferredEnc
	s.stateMu.Unlock()

	go func() {
		frameDur := time.Second / time.Duration(maxInt(15, fps))
		for {
			select {
			case <-ctx.Done():
				return
			case <-s.stopCh:
				cancel()
				return
			default:
			}

			err := startPlatformCapture(ctx, pref, mon, fps, kbps, maxW, func(au h264AccessUnit) {
				if au.IsKeyframe {
					s.stateMu.Lock()
					s.lastKeyframe = append(s.lastKeyframe[:0], au.Data...)
					s.lastKeyframeAt = time.Now()
					s.stateMu.Unlock()
				}
				_ = s.videoTrack.WriteSample(media.Sample{
					Data:     au.Data,
					Duration: frameDur,
				})
			})
			if ctx.Err() != nil {
				return
			}
			log.Printf("[capture] gen=%d ended: %v", gen, err)
			select {
			case <-time.After(1500 * time.Millisecond):
			case <-ctx.Done():
				return
			case <-s.stopCh:
				return
			}
		}
	}()
}

func (s *ActiveSession) replayCachedKeyframe() {
	s.stateMu.Lock()
	kf := append([]byte(nil), s.lastKeyframe...)
	fps := s.fps
	s.stateMu.Unlock()
	if len(kf) == 0 {
		return
	}
	_ = s.videoTrack.WriteSample(media.Sample{
		Data:     kf,
		Duration: time.Second / time.Duration(maxInt(15, fps)),
	})
}

func (s *ActiveSession) sendJSON(v any) {
	raw, err := json.Marshal(v)
	if err != nil {
		return
	}
	s.dcMu.RLock()
	dc := s.dc
	s.dcMu.RUnlock()
	if dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen {
		_ = dc.SendText(string(raw))
	}
}

func (s *ActiveSession) sendDisplayList() {
	s.stateMu.Lock()
	curID := s.activeDisplay.ID
	list := enumerateDisplays(curID)
	s.displays = list
	for _, d := range list {
		if d.Active {
			s.activeDisplay = d
			break
		}
	}
	s.stateMu.Unlock()

	items := make([]map[string]any, 0, len(list))
	for _, d := range list {
		items = append(items, map[string]any{
			"index":  d.Index,
			"id":     d.ID,
			"width":  d.Width,
			"height": d.Height,
			"main":   d.Main,
			"active": d.Active,
		})
	}
	s.sendJSON(map[string]any{
		"type":     "display_list",
		"displays": items,
	})
}

func (s *ActiveSession) currentMonitor() DisplayInfo {
	s.stateMu.Lock()
	defer s.stateMu.Unlock()
	return s.activeDisplay
}

func (s *ActiveSession) handleDataMessage(raw []byte) {
	var msg struct {
		Type       string  `json:"type"`
		X          float64 `json:"x"`
		Y          float64 `json:"y"`
		Button     int     `json:"button"`
		DX         int     `json:"dx"`
		DY         int     `json:"dy"`
		Code       string  `json:"code"`
		Text       string  `json:"text"`
		Backspaces int     `json:"backspaces"`
		Meta       bool    `json:"meta"`
		Ctrl       bool    `json:"ctrl"`
		Alt        bool    `json:"alt"`
		Shift      bool    `json:"shift"`
		Action     string  `json:"action"`
		ID         uint32  `json:"id"`
		Kbps       int     `json:"kbps"`
		Fps        int     `json:"fps"`
		MaxWidth   int     `json:"max_width"`
	}
	if err := json.Unmarshal(raw, &msg); err != nil {
		return
	}

	switch msg.Type {
	case "mouse_move":
		injectMouseMove(msg.X, msg.Y, s.currentMonitor())
	case "mouse_down":
		injectMouseButton(msg.Button, true, msg.X, msg.Y, s.currentMonitor())
	case "mouse_up":
		injectMouseButton(msg.Button, false, msg.X, msg.Y, s.currentMonitor())
	case "wheel":
		injectMouseWheel(msg.DX, msg.DY)
	case "key_down":
		injectKeyEvent(msg.Code, true, msg.Meta, msg.Ctrl, msg.Alt, msg.Shift)
	case "key_up":
		injectKeyEvent(msg.Code, false, msg.Meta, msg.Ctrl, msg.Alt, msg.Shift)
		// Auto-sync Windows clipboard back to controller shortly after Ctrl+C / Cmd+C
		if msg.Code == "KeyC" && (msg.Ctrl || msg.Meta) {
			go func() {
				time.Sleep(180 * time.Millisecond)
				if clip := readSystemClipboard(); clip != "" {
					s.sendJSON(map[string]any{"type": "clipboard_data", "text": clip, "auto": true})
				}
			}()
		}
	case "text":
		injectUnicodeText(msg.Text, msg.Backspaces)
	case "quick_action":
		injectQuickAction(msg.Action)
		if msg.Action == "copy" {
			go func() {
				time.Sleep(180 * time.Millisecond)
				if clip := readSystemClipboard(); clip != "" {
					s.sendJSON(map[string]any{"type": "clipboard_data", "text": clip, "auto": false})
				}
			}()
		}
	case "clipboard_set":
		writeSystemClipboard(msg.Text)
	case "clipboard_get":
		clip := readSystemClipboard()
		s.sendJSON(map[string]any{"type": "clipboard_data", "text": clip, "auto": false})
	case "list_displays":
		s.sendDisplayList()
	case "switch_display":
		if msg.ID != 0 {
			s.stateMu.Lock()
			list := enumerateDisplays(msg.ID)
			changed := false
			for _, d := range list {
				if d.ID == msg.ID {
					if s.activeDisplay.ID != d.ID {
						s.activeDisplay = d
						changed = true
					}
					break
				}
			}
			s.displays = list
			s.stateMu.Unlock()
			s.sendDisplayList()
			if changed {
				s.restartCapture()
			}
		}
	case "keyframe":
		s.replayCachedKeyframe()
	case "quality":
		needRestart := false
		s.stateMu.Lock()
		if msg.Kbps >= 800 && msg.Kbps <= 20000 {
			diff := msg.Kbps - s.bitrateKbps
			if diff < 0 {
				diff = -diff
			}
			if diff >= 1200 {
				s.bitrateKbps = msg.Kbps
				needRestart = true
			}
		}
		if msg.MaxWidth >= 720 && msg.MaxWidth <= 3840 && msg.MaxWidth != s.maxWidth {
			s.maxWidth = msg.MaxWidth
			needRestart = true
		}
		s.stateMu.Unlock()
		if needRestart {
			s.restartCapture()
		}
	case "set_fps":
		if msg.Fps >= 15 && msg.Fps <= 60 {
			s.stateMu.Lock()
			changed := s.fps != msg.Fps
			s.fps = msg.Fps
			s.stateMu.Unlock()
			if changed {
				s.restartCapture()
			}
		}
	}
}

func (s *ActiveSession) Close() {
	s.closeOnce.Do(func() {
		close(s.stopCh)
		s.stateMu.Lock()
		if s.capCancel != nil {
			s.capCancel()
			s.capCancel = nil
		}
		s.stateMu.Unlock()
		releaseAllModifiers()
		_ = s.pc.Close()
		if s.onClosed != nil {
			s.onClosed(s)
		}
	})
}
