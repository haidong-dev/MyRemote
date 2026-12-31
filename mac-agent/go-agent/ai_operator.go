package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	aiMaxStepsDefault      = 14
	aiConfirmTimeout       = 90 * time.Second
	aiSnapshotTimeout      = 8 * time.Second
	aiModelRequestTimeout  = 45 * time.Second
	agyExecTimeout         = 5 * time.Minute
)

type aiUIElement struct {
	Role  string `json:"role"`
	Label string `json:"label"`
	NX    int    `json:"nx"`
	NY    int    `json:"ny"`
}

type aiDisplaySummary struct {
	Index  int  `json:"index"`
	ID     int  `json:"id"`
	Main   bool `json:"main"`
	Active bool `json:"active"`
}

type aiSnapshotResp struct {
	Type            string             `json:"type"`
	ReqID           string             `json:"req_id"`
	ImageB64        string             `json:"image_b64"`
	Width           int                `json:"width"`
	Height          int                `json:"height"`
	LogicalWidth    int                `json:"logical_width"`
	LogicalHeight   int                `json:"logical_height"`
	FrontApp        string             `json:"front_app"`
	RunningApps     []string           `json:"running_apps"`
	UIElements      []aiUIElement      `json:"ui_elements,omitempty"`
	Displays        []aiDisplaySummary `json:"displays,omitempty"`
	IsPortraitSlice bool               `json:"is_portrait_slice"`
	Cropped         bool               `json:"cropped"`
	Locked          bool               `json:"locked"`
	Error           string             `json:"error"`
}

type aiModelDecision struct {
	Thought    string   `json:"thought"`
	Status     string   `json:"status"`
	Risk       string   `json:"risk"`
	RiskReason string   `json:"risk_reason"`
	Action     string   `json:"action"`
	X          *float64 `json:"x,omitempty"`
	Y          *float64 `json:"y,omitempty"`
	X2         *float64 `json:"x2,omitempty"`
	Y2         *float64 `json:"y2,omitempty"`
	Text       string   `json:"text,omitempty"`
	Enter      bool     `json:"enter,omitempty"`
	Keys       []string `json:"keys,omitempty"`
	App        string   `json:"app,omitempty"`
	URL        string   `json:"url,omitempty"`
	DX         int      `json:"dx,omitempty"`
	DY         int      `json:"dy,omitempty"`
	MS         int      `json:"ms,omitempty"`
	Summary    string   `json:"summary,omitempty"`
	// Internal fast-path hint: when true, emit done immediately after executing this single action.
	FinishAfter bool `json:"-"`
}

type aiVisionEndpoint struct {
	Name    string
	BaseURL string
	APIKey  string
	Model   string
}

type aiOperator struct {
	sess *ActiveSession

	mu                sync.Mutex
	activeTaskID      string
	activeEngine      string // "gui" | "antigravity"
	activeInstruction string
	cancelFn          context.CancelFunc
	steerQueue        []string
	steerCh           chan struct{}
	pendingSnapMu     sync.Mutex
	pendingSnaps      map[string]chan aiSnapshotResp
	pendingConfirm    map[string]chan bool
	httpClient        *http.Client
}

func newAIOperator(sess *ActiveSession) *aiOperator {
	return &aiOperator{
		sess:           sess,
		steerCh:        make(chan struct{}, 1),
		pendingSnaps:   make(map[string]chan aiSnapshotResp),
		pendingConfirm: make(map[string]chan bool),
		httpClient:     &http.Client{Timeout: aiModelRequestTimeout},
	}
}

// steer injects a real-time mid-task voice/text correction (Skydive-style interrupt & steer).
func (op *aiOperator) steer(instruction string) {
	instruction = strings.TrimSpace(instruction)
	if instruction == "" {
		return
	}
	op.mu.Lock()
	running := op.cancelFn != nil
	engine := op.activeEngine
	taskID := op.activeTaskID
	origInstruction := op.activeInstruction
	if running && engine == "gui" {
		op.steerQueue = append(op.steerQueue, instruction)
		select {
		case op.steerCh <- struct{}{}:
		default:
		}
		op.mu.Unlock()
		log.Printf("[ai-op] steer-gui task=%s steer=%q", taskID, instruction)
		op.emitStatusEx(taskID, "running", 0, aiMaxStepsDefault, "收到插话纠偏："+instruction, "steer", nil, nil, false, "", "", "gui", "", "已收到你的实时插话，下一步立即按新方向转向，无需重来。")
		return
	}
	op.mu.Unlock()

	if running && engine == "antigravity" {
		merged := fmt.Sprintf("原任务：%s\n用户执行中实时插话纠偏（请以最新方向为准继续完成）：%s", origInstruction, instruction)
		log.Printf("[ai-op] steer-antigravity task=%s steer=%q", taskID, instruction)
		op.start("", merged)
		return
	}

	op.start("", instruction)
}

func (op *aiOperator) drainSteers() []string {
	op.mu.Lock()
	defer op.mu.Unlock()
	if len(op.steerQueue) == 0 {
		return nil
	}
	out := make([]string, len(op.steerQueue))
	copy(out, op.steerQueue)
	op.steerQueue = nil
	return out
}

func (op *aiOperator) sleepCtxOrSteer(ctx context.Context, d time.Duration) bool {
	if d <= 0 {
		return ctx.Err() == nil
	}
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-op.steerCh:
		return true
	case <-t.C:
		return true
	}
}

func (op *aiOperator) isRunning() bool {
	op.mu.Lock()
	defer op.mu.Unlock()
	return op.cancelFn != nil
}

func (op *aiOperator) isBackgroundAgent() bool {
	op.mu.Lock()
	defer op.mu.Unlock()
	return op.cancelFn != nil && op.activeEngine == "antigravity"
}

func (op *aiOperator) deliverSnapshot(raw []byte) bool {
	var peek struct {
		Type string `json:"type"`
	}
	if json.Unmarshal(raw, &peek) != nil || peek.Type != "ai_snapshot_resp" {
		return false
	}
	var resp aiSnapshotResp
	if err := json.Unmarshal(raw, &resp); err != nil {
		return true
	}
	op.pendingSnapMu.Lock()
	ch, ok := op.pendingSnaps[resp.ReqID]
	if ok {
		delete(op.pendingSnaps, resp.ReqID)
	}
	op.pendingSnapMu.Unlock()
	if ok {
		select {
		case ch <- resp:
		default:
		}
	}
	return true
}

func (op *aiOperator) resolveConfirm(confirmID string, approved bool) {
	op.mu.Lock()
	ch, ok := op.pendingConfirm[confirmID]
	if ok {
		delete(op.pendingConfirm, confirmID)
	}
	op.mu.Unlock()
	if ok {
		select {
		case ch <- approved:
		default:
		}
	}
}

func (op *aiOperator) cancel(reason string) {
	op.mu.Lock()
	cancel := op.cancelFn
	taskID := op.activeTaskID
	engine := op.activeEngine
	op.cancelFn = nil
	op.activeTaskID = ""
	op.activeEngine = ""
	for cid, ch := range op.pendingConfirm {
		select {
		case ch <- false:
		default:
		}
		delete(op.pendingConfirm, cid)
	}
	op.mu.Unlock()

	if cancel != nil {
		cancel()
		if reason != "" {
			op.emitStatusEx(taskID, "cancelled", 0, aiMaxStepsDefault, reason, "", nil, nil, false, "", "", engine, "", "")
		}
	}
}

func (op *aiOperator) start(taskID, instruction string) {
	op.startWithContext(taskID, instruction, nil, nil, false, "")
}

func (op *aiOperator) steerWithAnchor(instruction string, anchorX, anchorY *float64) {
	op.steerWithContext(instruction, anchorX, anchorY, "")
}

func (op *aiOperator) steerWithContext(instruction string, anchorX, anchorY *float64, phoneClipboard string) {
	instruction = strings.TrimSpace(instruction)
	if instruction == "" {
		return
	}
	if anchorX != nil && anchorY != nil && *anchorX >= 0 && *anchorX <= 1 && *anchorY >= 0 && *anchorY <= 1 {
		instruction = fmt.Sprintf("%s（用户已在屏幕上标出精确落点坐标 x=%.3f, y=%.3f，请优先操作该位置）", instruction, *anchorX, *anchorY)
	}
	if !op.isRunning() && strings.TrimSpace(phoneClipboard) != "" {
		op.startWithContext("", instruction, anchorX, anchorY, false, phoneClipboard)
		return
	}
	op.steer(instruction)
}

func (op *aiOperator) startWithAnchor(taskID, instruction string, anchorX, anchorY *float64, anchorCropped bool) {
	op.startWithContext(taskID, instruction, anchorX, anchorY, anchorCropped, "")
}

func (op *aiOperator) startWithContext(taskID, instruction string, anchorX, anchorY *float64, anchorCropped bool, phoneClipboard string) {
	instruction = strings.TrimSpace(instruction)
	if instruction == "" {
		return
	}
	rawInstruction := instruction
	if taskID == "" {
		taskID = fmt.Sprintf("ai_%d", time.Now().UnixMilli())
	}

	// Cancel any existing task cleanly before launching the new one.
	op.cancel("")

	// 0ms Point-and-Speak direct click fast-path when user tapped a target anchor on phone screen!
	if anchorX != nil && anchorY != nil && *anchorX >= 0 && *anchorX <= 1 && *anchorY >= 0 && *anchorY <= 1 {
		if fp, ok := tryAnchorDirectClickFastPath(instruction, *anchorX, *anchorY); ok {
			ctx, cancel := context.WithCancel(context.Background())
			op.mu.Lock()
			op.activeTaskID = taskID
			op.activeEngine = "fast"
			op.activeInstruction = instruction
			op.steerQueue = nil
			op.cancelFn = cancel
			op.mu.Unlock()
			go func() {
				defer func() {
					op.mu.Lock()
					if op.activeTaskID == taskID {
						op.activeTaskID = ""
						op.activeEngine = ""
						op.cancelFn = nil
					}
					op.mu.Unlock()
				}()
				log.Printf("[ai-op] anchor-fast-path task=%s action=%s (%.3f,%.3f) instruction=%q", taskID, fp.Action, *anchorX, *anchorY, instruction)
				op.emitStatusEx(taskID, "running", 1, 1, fp.Status, fp.Action, anchorX, anchorY, anchorCropped, "", "", "fast", "", fp.Thought)
				isPortrait := op.sess != nil && op.sess.isPortraitSlice()
				_, execErr := op.executeAction(ctx, fp, aiSnapshotResp{IsPortraitSlice: isPortrait, Cropped: anchorCropped})
				if ctx.Err() != nil {
					return
				}
				if execErr != nil {
					op.emitStatusEx(taskID, "error", 1, 1, fmt.Sprintf("执行失败：%v", execErr), fp.Action, anchorX, anchorY, anchorCropped, "", "", "fast", "", fp.Thought)
					return
				}
				op.emitStatusEx(taskID, "done", 1, 1, fp.Summary, "done", anchorX, anchorY, anchorCropped, "", "", "fast", "", fp.Thought)
			}()
			return
		}
		// For compound instructions with a pinned screen target, inject the exact normalized anchor into the instruction.
		instruction = fmt.Sprintf("%s\n[用户已在屏幕上用手指标出精确目标位置：归一化坐标 (x=%.3f, y=%.3f)，请优先以该位置元素作为操作焦点]", instruction, *anchorX, *anchorY)
	}

	ctx, cancel := context.WithCancel(context.Background())
	op.mu.Lock()
	op.activeTaskID = taskID
	op.activeEngine = "gui"
	op.activeInstruction = instruction
	op.steerQueue = nil
	op.cancelFn = cancel
	op.mu.Unlock()

	go op.runLoop(ctx, taskID, instruction, rawInstruction, phoneClipboard, anchorX, anchorY, anchorCropped)
}

func tryAnchorDirectClickFastPath(instruction string, nx, ny float64) (aiModelDecision, bool) {
	s := strings.Trim(strings.TrimSpace(instruction), "。？！?!，, ")
	x, y := nx, ny
	switch s {
	case "点这里", "点击这里", "点一下", "点这个", "点击这个", "打开这个", "选这个", "选中这个", "按这里", "按这个":
		return aiModelDecision{Thought: "指哪打哪 0ms 直点", Status: "点击指定位置", Summary: "已点击指定位置", Risk: "low", Action: "click", X: &x, Y: &y, FinishAfter: true}, true
	case "双击这里", "双击这个", "双击打开", "双击":
		return aiModelDecision{Thought: "指哪打哪 0ms 双击", Status: "双击指定位置", Summary: "已双击指定位置", Risk: "low", Action: "double_click", X: &x, Y: &y, FinishAfter: true}, true
	case "右键这里", "右键这个", "右键", "右击这里":
		return aiModelDecision{Thought: "指哪打哪 0ms 右键", Status: "右键点击指定位置", Summary: "已右键点击指定位置", Risk: "low", Action: "right_click", X: &x, Y: &y, FinishAfter: true}, true
	}
	return aiModelDecision{}, false
}

func (op *aiOperator) emitStatus(
	taskID, state string,
	step, maxSteps int,
	message, action string,
	nx, ny *float64,
	cropped bool,
	confirmID, riskReason string,
) {
	op.emitStatusEx(taskID, state, step, maxSteps, message, action, nx, ny, cropped, confirmID, riskReason, "gui", "", "")
}

func (op *aiOperator) emitStatusEx(
	taskID, state string,
	step, maxSteps int,
	message, action string,
	nx, ny *float64,
	cropped bool,
	confirmID, riskReason string,
	engine, detail, thought string,
) {
	if op.sess == nil {
		return
	}
	payload := map[string]any{
		"type":      "ai_status",
		"task_id":   taskID,
		"state":     state,
		"step":      step,
		"max_steps": maxSteps,
		"message":   message,
		"cropped":   cropped,
	}
	if engine != "" {
		payload["engine"] = engine
	}
	if detail != "" {
		payload["detail"] = detail
	}
	if thought != "" {
		payload["thought"] = thought
	}
	if action != "" {
		payload["action"] = action
	}
	if nx != nil && ny != nil {
		payload["x"] = *nx
		payload["y"] = *ny
	}
	if confirmID != "" {
		payload["confirm_id"] = confirmID
	}
	if riskReason != "" {
		payload["risk_reason"] = riskReason
	}
	raw, err := json.Marshal(payload)
	if err == nil {
		op.sess.enqueueControlPayload(raw)
	}
}

func (op *aiOperator) requestSnapshot(ctx context.Context) (aiSnapshotResp, error) {
	reqID := fmt.Sprintf("snap_%d", time.Now().UnixNano())
	ch := make(chan aiSnapshotResp, 1)
	op.pendingSnapMu.Lock()
	op.pendingSnaps[reqID] = ch
	op.pendingSnapMu.Unlock()

	defer func() {
		op.pendingSnapMu.Lock()
		delete(op.pendingSnaps, reqID)
		op.pendingSnapMu.Unlock()
	}()

	reqBytes, _ := json.Marshal(map[string]any{
		"type":   "ai_snapshot",
		"req_id": reqID,
	})
	op.sess.sendHelper(reqBytes)

	timer := time.NewTimer(aiSnapshotTimeout)
	defer timer.Stop()

	select {
	case <-ctx.Done():
		return aiSnapshotResp{}, ctx.Err()
	case <-timer.C:
		return aiSnapshotResp{}, fmt.Errorf("截屏超时，请确认 Mac 已解锁且录屏权限正常")
	case resp := <-ch:
		if resp.Error != "" {
			return resp, fmt.Errorf("截屏失败: %s", resp.Error)
		}
		if resp.ImageB64 == "" {
			return resp, fmt.Errorf("截屏返回空画面")
		}
		return resp, nil
	}
}

func (op *aiOperator) runLoop(ctx context.Context, taskID, instruction, rawInstruction, phoneClipboard string, anchorX, anchorY *float64, anchorCropped bool) {
	defer func() {
		op.mu.Lock()
		if op.activeTaskID == taskID {
			op.activeTaskID = ""
			op.activeEngine = ""
			op.cancelFn = nil
		}
		op.mu.Unlock()
	}()

	// Route 0: Zero-latency Desktop-Hard-on-Phone Voice Engine (file transfer, drag-drop paste to app,
	// copy/select-all/URL-to-phone, paste phone clipboard, screenshot-to-phone, window split/snap, hotkeys).
	if anchorX != nil && anchorY != nil && (strings.Contains(rawInstruction, "粘贴") || strings.Contains(rawInstruction, "粘到") || strings.Contains(rawInstruction, "贴到")) {
		isPortrait := op.sess != nil && op.sess.isPortraitSlice()
		_, _ = op.executeAction(ctx, aiModelDecision{Action: "click", X: anchorX, Y: anchorY}, aiSnapshotResp{IsPortraitSlice: isPortrait, Cropped: anchorCropped})
		time.Sleep(160 * time.Millisecond)
	}
	if res := op.tryDesktopVoiceOp(rawInstruction, phoneClipboard); res.Handled {
		log.Printf("[ai-op] desktop-voice-op task=%s action=%s err=%v instruction=%q", taskID, res.Action, res.Err, rawInstruction)
		op.emitStatusEx(taskID, "running", 1, 1, res.Status, res.Action, anchorX, anchorY, anchorCropped, "", "", "fast", res.Detail, res.Thought)
		if ctx.Err() != nil {
			return
		}
		if res.Err != nil {
			msg := strings.TrimSpace(res.Summary)
			if msg == "" {
				msg = fmt.Sprintf("执行失败：%v", res.Err)
			}
			op.emitStatusEx(taskID, "error", 1, 1, msg, res.Action, anchorX, anchorY, anchorCropped, "", "", "fast", res.Detail, res.Thought)
			return
		}
		summary := strings.TrimSpace(res.Summary)
		if summary == "" {
			summary = res.Status
		}
		op.emitStatusEx(taskID, "done", 1, 1, summary, "done", anchorX, anchorY, anchorCropped, "", "", "fast", res.Detail, res.Thought)
		return
	}

	// Route 1: Ultra-fast 0ms single-action GUI path (open app / open site / scroll / refresh / back)
	if fp, ok := tryFastPathDecision(instruction); ok && fp.FinishAfter {
		log.Printf("[ai-op] fast-path task=%s action=%s args=%s instruction=%q", taskID, fp.Action, formatDecisionArgs(fp), instruction)
		op.emitStatusEx(taskID, "running", 1, 1, fp.Status, fp.Action, nil, nil, false, "", "", "fast", "", fp.Thought)
		isPortrait := op.sess != nil && op.sess.isPortraitSlice()
		_, execErr := op.executeAction(ctx, fp, aiSnapshotResp{IsPortraitSlice: isPortrait})
		if ctx.Err() != nil {
			return
		}
		if execErr != nil {
			op.emitStatusEx(taskID, "error", 1, 1, fmt.Sprintf("执行失败：%v", execErr), fp.Action, nil, nil, false, "", "", "fast", "", fp.Thought)
			return
		}
		summary := strings.TrimSpace(fp.Summary)
		if summary == "" {
			summary = fp.Status
		}
		op.emitStatusEx(taskID, "done", 1, 1, summary, "done", nil, nil, false, "", "", "fast", "", fp.Thought)
		return
	}

	// Route 2: Local Google Antigravity Agent (agy CLI) for files, code, shell, skills, research, or explicit mentions!
	if agyPrompt, useAgy := routeToAntigravity(instruction); useAgy {
		if agyBin := findAntigravityBinary(); agyBin != "" {
			op.mu.Lock()
			if op.activeTaskID == taskID {
				op.activeEngine = "antigravity"
			}
			op.mu.Unlock()
			op.runAntigravityAgent(ctx, taskID, agyBin, agyPrompt)
			return
		}
		log.Printf("[ai-op] antigravity route requested but agy binary not found; falling back to GUI vision agent")
	}

	endpoints := discoverVisionEndpoints()

	if len(endpoints) == 0 {
		op.emitStatus(taskID, "error", 0, aiMaxStepsDefault, "未检测到可用的视觉模型密钥（请在 Mac 上配置 SILICONFLOW_API_KEY 或 MYREMOTE_AI_API_KEY）", "", nil, nil, false, "", "")
		return
	}

	log.Printf("[ai-op] start task=%s model=%s instruction=%q", taskID, endpoints[0].Model, instruction)
	op.emitStatus(taskID, "running", 0, aiMaxStepsDefault, "正在查看 Mac 屏幕…", "observe", nil, nil, false, "", "")

	var history []string
	var lastImgHash string
	latestSteer := ""
	stagnantCount := 0
	consecutiveWaits := 0
	openAppCount := make(map[string]int)
	pureOpenIntent := isPureOpenAppIntent(instruction)

	for step := 1; step <= aiMaxStepsDefault; step++ {
		if ctx.Err() != nil {
			return
		}
		if steers := op.drainSteers(); len(steers) > 0 {
			for _, st := range steers {
				history = append(history, fmt.Sprintf("用户中途插话纠偏（最高优先级）: %s", st))
				latestSteer = st
			}
			pureOpenIntent = false
			stagnantCount = 0
			consecutiveWaits = 0
		}

		// Step-1 fast-path for browser search (e.g. "查一下杭州明天天气"): execute immediately without waiting for initial screenshot!
		if step == 1 {
			if fp, ok := tryFastPathDecision(instruction); ok && !fp.FinishAfter {
				log.Printf("[ai-op] step=1 model=fast-path action=%s args=%s status=%q", fp.Action, formatDecisionArgs(fp), fp.Status)
				op.emitStatusEx(taskID, "running", 1, aiMaxStepsDefault, fp.Status, fp.Action, nil, nil, false, "", "", "gui", "", fp.Thought)
				isPortrait := op.sess != nil && op.sess.isPortraitSlice()
				execNote, execErr := op.executeAction(ctx, fp, aiSnapshotResp{IsPortraitSlice: isPortrait})
				if ctx.Err() != nil {
					return
				}
				if execErr == nil {
					history = append(history, fmt.Sprintf("第1步 %s (%s): %s", fp.Action, fp.Status, execNote))
					if !sleepCtx(ctx, 1300*time.Millisecond) {
						return
					}
					continue
				}
			}
		}

		snap, err := op.requestSnapshot(ctx)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			op.emitStatus(taskID, "error", step, aiMaxStepsDefault, err.Error(), "", nil, nil, false, "", "")
			return
		}
		if snap.Locked {
			op.emitStatus(taskID, "error", step, aiMaxStepsDefault, "Mac 处于锁屏状态，请先在手机解锁后再下发指令", "", nil, nil, false, "", "")
			return
		}

		h := sha256.Sum256([]byte(snap.ImageB64))
		imgHash := hex.EncodeToString(h[:8])
		if imgHash == lastImgHash && step > 1 {
			stagnantCount++
		} else {
			stagnantCount = 0
		}
		lastImgHash = imgHash

		// If screen didn't change on previous action, prefer higher-precision 32B endpoint if available.
		ordered := endpoints
		if stagnantCount >= 1 && len(endpoints) > 1 {
			for i, ep := range endpoints {
				if strings.Contains(ep.Model, "32B") && i != 0 {
					reordered := make([]aiVisionEndpoint, 0, len(endpoints))
					reordered = append(reordered, ep)
					for j, o := range endpoints {
						if j != i {
							reordered = append(reordered, o)
						}
					}
					ordered = reordered
					break
				}
			}
		}

		bounceWarning := ""
		for appName, cnt := range openAppCount {
			if cnt >= 2 {
				bounceWarning = fmt.Sprintf("你已经反复切换 %s %d 次，切勿再次点击窗口外区域或重复 open_app；请改用 open_url 直达网址，或直接用 hotkey（如 cmd+l）聚焦地址栏后再 type（且省略 x/y）！", appName, cnt)
				break
			}
		}

		dec, usedModel, err := op.queryVisionDecision(ctx, ordered, instruction, snap, history, step, stagnantCount, bounceWarning, latestSteer)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			log.Printf("[ai-op] step=%d vision err: %v", step, err)
			op.emitStatus(taskID, "error", step, aiMaxStepsDefault, fmt.Sprintf("视觉推理失败：%v", err), "", nil, nil, snap.Cropped, "", "")
			return
		}

		action := strings.ToLower(strings.TrimSpace(dec.Action))
		statusText := strings.TrimSpace(dec.Status)
		if statusText == "" {
			statusText = fmt.Sprintf("步骤 %d：%s", step, action)
		}
		if action == "open_app" {
			openAppCount[resolveMacAppName(dec.App)]++
		}
		if action == "wait" {
			consecutiveWaits++
		} else {
			consecutiveWaits = 0
		}
		log.Printf("[ai-op] step=%d model=%s front=%q cropped=%v action=%s risk=%s args=%s status=%q thought=%q",
			step, usedModel, snap.FrontApp, snap.Cropped, action, dec.Risk, formatDecisionArgs(dec), statusText, dec.Thought)

		// Hard guard 1: Never echo a pure "打开XX" meta-instruction into the newly opened app's input box!
		if action == "type" && pureOpenIntent && isInstructionEcho(dec.Text, instruction) {
			doneMsg := "已打开 " + snap.FrontApp
			if snap.FrontApp == "" {
				doneMsg = "已完成打开操作"
			}
			log.Printf("[ai-op] guard intercepted meta-instruction echo type=%q -> done (%s)", dec.Text, doneMsg)
			op.emitStatus(taskID, "done", step, aiMaxStepsDefault, doneMsg, "done", nil, nil, snap.Cropped, "", "")
			return
		}

		// Hard guard 2: Prevent endless wait loops when target app/page is already open.
		if consecutiveWaits >= 3 {
			doneMsg := "当前操作已完成，请查看画面"
			if snap.FrontApp != "" {
				doneMsg = "已切到 " + snap.FrontApp + "，请查看画面"
			}
			log.Printf("[ai-op] guard stopped %d consecutive waits -> done", consecutiveWaits)
			op.emitStatus(taskID, "done", step, aiMaxStepsDefault, doneMsg, "done", nil, nil, snap.Cropped, "", "")
			return
		}

		if action == "done" {
			summary := strings.TrimSpace(dec.Summary)
			if summary == "" {
				summary = statusText
			}
			op.emitStatusEx(taskID, "done", step, aiMaxStepsDefault, summary, "done", nil, nil, snap.Cropped, "", "", "gui", "", dec.Thought)
			return
		}
		if action == "fail" {
			summary := strings.TrimSpace(dec.Summary)
			if summary == "" {
				summary = statusText
			}
			op.emitStatusEx(taskID, "error", step, aiMaxStepsDefault, summary, "fail", nil, nil, snap.Cropped, "", "", "gui", "", dec.Thought)
			return
		}

		// High-risk guard: pause and wait for user tap on phone before executing irreversible/external action.
		needConfirm := strings.EqualFold(strings.TrimSpace(dec.Risk), "high") || isHeuristicHighRisk(dec)
		if needConfirm {
			confirmID := fmt.Sprintf("cfm_%d_%d", time.Now().UnixMilli(), step)
			reason := strings.TrimSpace(dec.RiskReason)
			if reason == "" {
				reason = statusText
			}
			ch := make(chan bool, 1)
			op.mu.Lock()
			op.pendingConfirm[confirmID] = ch
			op.mu.Unlock()

			nx, ny := normalizedCoord(dec.X, dec.Y)
			op.emitStatusEx(taskID, "confirm", step, aiMaxStepsDefault, statusText, action, nx, ny, snap.Cropped, confirmID, reason, "gui", "", dec.Thought)

			approved := false
			t := time.NewTimer(aiConfirmTimeout)
			select {
			case <-ctx.Done():
				t.Stop()
				return
			case <-t.C:
				approved = false
			case approved = <-ch:
				t.Stop()
			}
			if !approved {
				op.emitStatus(taskID, "cancelled", step, aiMaxStepsDefault, "已取消该高风险操作", action, nil, nil, snap.Cropped, "", "")
				return
			}
		}

		nx, ny := normalizedCoord(dec.X, dec.Y)
		op.emitStatusEx(taskID, "running", step, aiMaxStepsDefault, statusText, action, nx, ny, snap.Cropped, "", "", "gui", "", dec.Thought)

		execNote, execErr := op.executeAction(ctx, dec, snap)
		if ctx.Err() != nil {
			return
		}
		if execErr != nil {
			history = append(history, fmt.Sprintf("第%d步 %s 失败: %v", step, action, execErr))
		} else {
			history = append(history, fmt.Sprintf("第%d步 %s (%s): %s", step, action, statusText, execNote))
			// If the user ONLY asked to open/switch an app (e.g. "打开我的反重力") and open_app succeeded,
			// conclude immediately instead of asking the VLM what to do next (prevents typing into the app!).
			if action == "open_app" && pureOpenIntent {
				summary := "已打开 " + resolveMacAppName(dec.App)
				log.Printf("[ai-op] pure open_app intent satisfied at step=%d -> done (%s)", step, summary)
				op.emitStatus(taskID, "done", step, aiMaxStepsDefault, summary, "done", nil, nil, snap.Cropped, "", "")
				return
			}
		}

		// Give macOS UI time to respond before next screenshot.
		waitDur := 480 * time.Millisecond
		switch action {
		case "open_app", "open_url":
			waitDur = 900 * time.Millisecond
		case "type":
			waitDur = 600 * time.Millisecond
		case "switch_display":
			waitDur = 750 * time.Millisecond
		case "wait":
			waitDur = 0
		case "scroll":
			waitDur = 380 * time.Millisecond
		}
		if waitDur > 0 {
			if !op.sleepCtxOrSteer(ctx, waitDur) {
				return
			}
		}
	}

	op.emitStatus(taskID, "done", aiMaxStepsDefault, aiMaxStepsDefault, "已执行完最大步数，请查看当前画面结果", "done", nil, nil, false, "", "")
}

// ============================================================================
// Route 2: Local Google Antigravity (agy) Agent Integration
// ============================================================================

func findAntigravityBinary() string {
	home, _ := os.UserHomeDir()
	candidates := []string{}
	if home != "" {
		candidates = append(candidates,
			filepath.Join(home, ".gemini", "bin", "agy"),
			filepath.Join(home, ".gemini", "antigravity-cli", "bin", "agy"),
			filepath.Join(home, ".antigravity", "bin", "agy"),
		)
	}
	candidates = append(candidates, "/opt/homebrew/bin/agy", "/usr/local/bin/agy")
	for _, p := range candidates {
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			return p
		}
	}
	if p, err := exec.LookPath("agy"); err == nil && p != "" {
		return p
	}
	return ""
}

func routeToAntigravity(instruction string) (string, bool) {
	s := strings.TrimSpace(instruction)
	if s == "" || isPureOpenAppIntent(s) {
		return "", false
	}
	lower := strings.ToLower(s)

	// 1. Explicit callout to Antigravity / AGY (highest priority!)
	explicitPrefixes := []string{
		"让谷歌反重力", "叫谷歌反重力", "用谷歌反重力", "谷歌反重力帮我", "谷歌反重力",
		"让反重力", "叫反重力", "用反重力", "反重力帮我", "反重力",
		"让agy", "用agy", "agy帮我", "agy ",
		"打开我的谷歌反重力", "打开谷歌反重力", "打开我的反重力", "打开反重力",
	}
	for _, p := range explicitPrefixes {
		if strings.HasPrefix(lower, p) {
			rest := strings.TrimSpace(s[len(p):])
			rest = strings.TrimLeft(rest, "，,：:、 ")
			if rest != "" {
				return rest, true
			}
		}
	}
	if strings.Contains(s, "反重力") || strings.Contains(lower, "antigravity") {
		return s, true
	}

	// 2. If it's clearly a pure screen-clicking GUI instruction, keep on GUI vision engine.
	for _, guiCue := range []string{
		"点一下", "点击", "双击", "右键", "拖到", "拖动", "往上滑", "往下滑", "滚动",
		"给微信", "发微信", "微信发给", "发消息给", "聊天窗口", "当前页面点", "确认付款", "点发送",
	} {
		if strings.Contains(s, guiCue) {
			return "", false
		}
	}

	// 3. Heavyweight local agent tasks: files, code, terminal, git, deploy, skills, analysis, writing.
	agentKeywords := []string{
		"文件", "文件夹", "目录", "桌面上的", "下载里的", "整理", "重命名", "统计", "导出",
		"pdf", "excel", "xlsx", "ppt", "表格", "代码", "脚本", "bug", "报错", "修复",
		"编译", "打包", "发布", "上架", "部署", "提交", "git", "push", "pull", "重启服务",
		"查日志", "日志", "终端", "命令", "端口", "进程", "服务器", "分析", "总结",
		"写一篇", "写文章", "调研", "排查", "最新进展", "财报", "股票", "生财", "知识星球",
		"钉钉反馈", "反馈工单", "工单", "skill", "技能", "备忘录里", "同步到开源",
	}
	for _, kw := range agentKeywords {
		if strings.Contains(lower, kw) {
			return s, true
		}
	}

	return "", false
}

func antigravityStepLabel(stepType string) string {
	t := strings.ToLower(strings.TrimSpace(stepType))
	switch {
	case strings.Contains(t, "run_command"), strings.Contains(t, "command"):
		return "反重力：正在执行命令…"
	case strings.Contains(t, "view_file"), strings.Contains(t, "read_file"), strings.Contains(t, "list_dir"), strings.Contains(t, "find"), strings.Contains(t, "grep"):
		return "反重力：正在检索本地文件…"
	case strings.Contains(t, "write"), strings.Contains(t, "edit"), strings.Contains(t, "replace"):
		return "反重力：正在修改文件…"
	case strings.Contains(t, "search_web"), strings.Contains(t, "browser"), strings.Contains(t, "url"):
		return "反重力：正在联网查询…"
	case strings.Contains(t, "subagent"), strings.Contains(t, "workflow"):
		return "反重力：正在调度子智能体…"
	case strings.Contains(t, "mcp"):
		return "反重力：正在调用工具…"
	case strings.Contains(t, "agent_response"), strings.Contains(t, "response"):
		return "反重力：正在生成回复…"
	default:
		return "反重力：正在处理任务…"
	}
}

func compactBannerSummary(full string) string {
	s := strings.TrimSpace(full)
	if s == "" {
		return "反重力已完成任务"
	}
	// Strip markdown headings/bullets for crisp 1-line banner preview
	lines := strings.Split(s, "\n")
	var picked string
	for _, l := range lines {
		clean := strings.TrimSpace(strings.TrimLeft(strings.TrimSpace(l), "#*-•> "))
		clean = strings.ReplaceAll(clean, "**", "")
		if clean != "" {
			picked = clean
			break
		}
	}
	if picked == "" {
		picked = s
	}
	runes := []rune(picked)
	if len(runes) > 48 {
		return string(runes[:48]) + "…"
	}
	return picked
}

func (op *aiOperator) runAntigravityAgent(ctx context.Context, taskID, agyBin, prompt string) {
	runCtx, cancel := context.WithTimeout(ctx, agyExecTimeout)
	defer cancel()

	log.Printf("[ai-op] start-antigravity task=%s bin=%s prompt=%q", taskID, agyBin, prompt)
	op.emitStatusEx(taskID, "running", 1, 0, "已转交谷歌反重力，正在启动…", "antigravity", nil, nil, false, "", "", "antigravity", "", "识别为本地深度/工具类任务，已自动分流给本机谷歌反重力（Antigravity）执行。")

	home, _ := os.UserHomeDir()
	workDir := home
	if envDir := strings.TrimSpace(os.Getenv("MYREMOTE_AI_WORKDIR")); envDir != "" {
		if st, err := os.Stat(envDir); err == nil && st.IsDir() {
			workDir = envDir
		}
	}

	wrappedPrompt := prompt + "\n\n（注：此指令来自用户手机远程端下发，请直接执行并在最后用简洁中文总结结果。）"
	cmd := exec.Command(agyBin,
		"-p", wrappedPrompt,
		"--output-format", "stream-json",
		"--dangerously-skip-permissions",
		"--print-timeout", "5m",
	)
	cmd.Dir = workDir
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}

	// Ensure full PATH even when myremote-agent is launched via launchd
	basePath := "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
	if home != "" {
		basePath = filepath.Join(home, ".gemini", "bin") + ":" +
			filepath.Join(home, ".local", "bin") + ":" + basePath
	}
	env := os.Environ()
	hasPath := false
	for i, kv := range env {
		if strings.HasPrefix(kv, "PATH=") {
			env[i] = "PATH=" + basePath + ":" + strings.TrimPrefix(kv, "PATH=")
			hasPath = true
			break
		}
	}
	if !hasPath {
		env = append(env, "PATH="+basePath)
	}
	env = append(env, "LANG=en_US.UTF-8", "LC_ALL=en_US.UTF-8")
	cmd.Env = env

	stdout, err := cmd.StdoutPipe()
	if err != nil {
		op.emitStatusEx(taskID, "error", 1, 0, fmt.Sprintf("启动反重力失败：%v", err), "antigravity", nil, nil, false, "", "", "antigravity", "", "")
		return
	}
	var stderrBuf bytes.Buffer
	cmd.Stderr = &stderrBuf

	if err := cmd.Start(); err != nil {
		op.emitStatusEx(taskID, "error", 1, 0, fmt.Sprintf("无法启动 agy：%v", err), "antigravity", nil, nil, false, "", "", "antigravity", "", "")
		return
	}

	// Kill entire process group cleanly if user cancels or timeout fires
	stopKill := make(chan struct{})
	go func() {
		select {
		case <-runCtx.Done():
			if cmd.Process != nil {
				_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
			}
		case <-stopKill:
		}
	}()

	scanner := bufio.NewScanner(stdout)
	scanner.Buffer(make([]byte, 64*1024), 4*1024*1024)

	stepCount := 1
	var finalResponse strings.Builder
	var thinkingBuf strings.Builder
	var resultText string
	var resultStatus string
	lastStepEmit := time.Time{}
	lastStepKey := ""

	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || !strings.HasPrefix(line, "{") {
			continue
		}
		var ev struct {
			Event      string `json:"event"`
			StepUpdate *struct {
				StepIndex     int    `json:"step_index"`
				State         string `json:"state"`
				StepType      string `json:"step_type"`
				ToolName      string `json:"tool_name"`
				TextDelta     string `json:"text_delta"`
				ThinkingDelta string `json:"thinking_delta"`
				Summary       string `json:"summary"`
			} `json:"step_update"`
			Result *struct {
				Status   string `json:"status"`
				Response string `json:"response"`
				Error    string `json:"error"`
			} `json:"result"`
		}
		if json.Unmarshal([]byte(line), &ev) != nil {
			continue
		}
		switch ev.Event {
		case "init":
			op.emitStatusEx(taskID, "running", 1, 0, "反重力已接单，正在思考…", "antigravity", nil, nil, false, "", "", "antigravity", "", "已连接本机工作区并加载工具与技能。")
		case "step_update":
			if ev.StepUpdate == nil {
				continue
			}
			su := ev.StepUpdate
			if su.TextDelta != "" {
				finalResponse.WriteString(su.TextDelta)
			}
			if su.ThinkingDelta != "" {
				thinkingBuf.WriteString(su.ThinkingDelta)
			}
			if su.StepIndex > 0 && su.StepIndex != stepCount {
				stepCount = su.StepIndex
			}
			key := fmt.Sprintf("%d:%s:%s", stepCount, su.StepType, su.ToolName)
			shouldEmit := su.StepType != "" && su.StepType != "user_input" && (key != lastStepKey || time.Since(lastStepEmit) > 650*time.Millisecond)
			if shouldEmit {
				lastStepEmit = time.Now()
				lastStepKey = key
				rawType := su.StepType
				if su.ToolName != "" {
					rawType = su.ToolName
				}
				label := antigravityStepLabel(rawType)
				thought := strings.TrimSpace(su.Summary)
				if thought == "" && thinkingBuf.Len() > 0 {
					tr := []rune(strings.TrimSpace(thinkingBuf.String()))
					if len(tr) > 140 {
						tr = tr[len(tr)-140:]
					}
					thought = string(tr)
				}
				if thought == "" && finalResponse.Len() > 0 {
					thought = compactBannerSummary(finalResponse.String())
				}
				op.emitStatusEx(taskID, "running", stepCount, 0, label, rawType, nil, nil, false, "", "", "antigravity", "", thought)
			}
		case "result":
			if ev.Result != nil {
				resultStatus = ev.Result.Status
				if strings.TrimSpace(ev.Result.Response) != "" {
					resultText = strings.TrimSpace(ev.Result.Response)
				} else if strings.TrimSpace(ev.Result.Error) != "" {
					resultText = strings.TrimSpace(ev.Result.Error)
				}
			}
		}
	}

	waitErr := cmd.Wait()
	close(stopKill)

	if ctx.Err() != nil {
		return
	}
	if runCtx.Err() == context.DeadlineExceeded {
		op.emitStatusEx(taskID, "error", stepCount, 0, "反重力执行超时（超过 5 分钟）", "antigravity", nil, nil, false, "", "", "antigravity", "", "")
		return
	}

	if resultText == "" {
		resultText = strings.TrimSpace(finalResponse.String())
	}
	if waitErr != nil && resultText == "" {
		errMsg := strings.TrimSpace(stderrBuf.String())
		if len(errMsg) > 120 {
			errMsg = errMsg[:120]
		}
		if errMsg == "" {
			errMsg = waitErr.Error()
		}
		log.Printf("[ai-op] antigravity failed task=%s err=%s", taskID, errMsg)
		op.emitStatusEx(taskID, "error", stepCount, 0, "反重力执行失败："+errMsg, "antigravity", nil, nil, false, "", "", "antigravity", "", "")
		return
	}

	detail := resultText
	if detailRunes := []rune(detail); len(detailRunes) > 4000 {
		detail = string(detailRunes[:4000]) + "\n…（内容较长，已在 Mac 反重力记录中完整保存）"
	}
	summary := compactBannerSummary(resultText)
	if resultStatus != "" && !strings.EqualFold(resultStatus, "SUCCESS") {
		op.emitStatusEx(taskID, "error", stepCount, 0, summary, "antigravity", nil, nil, false, "", "", "antigravity", detail, "")
		return
	}

	log.Printf("[ai-op] antigravity done task=%s steps=%d summary=%q", taskID, stepCount, summary)
	op.emitStatusEx(taskID, "done", stepCount, 0, summary, "done", nil, nil, false, "", "", "antigravity", detail, "")
}

func isHeuristicHighRisk(dec aiModelDecision) bool {
	joined := strings.ToLower(dec.Status + " " + dec.Thought + " " + dec.Text)
	highWords := []string{"付款", "支付", "转账", "确认付款", "立即支付", "清空废纸篓", "永久删除", "关机", "重启电脑", "rm -rf"}
	for _, w := range highWords {
		if strings.Contains(joined, w) {
			return true
		}
	}
	return false
}

func normalizedCoord(x, y *float64) (*float64, *float64) {
	if x == nil || y == nil {
		return nil, nil
	}
	nx := clamp01(*x / 1000.0)
	ny := clamp01(*y / 1000.0)
	return &nx, &ny
}

func clamp01(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return v
}

func sleepCtx(ctx context.Context, d time.Duration) bool {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-t.C:
		return true
	}
}

func isPureOpenAppIntent(instruction string) bool {
	s := strings.TrimSpace(instruction)
	s = strings.Trim(s, "。？！?!，, ")
	if s == "" || len([]rune(s)) > 24 {
		return false
	}
	// If it contains any secondary action verb or connector, it is NOT a pure open-app command.
	for _, verb := range []string{
		"查", "搜", "问", "发", "写", "输入", "打字", "点", "关", "退", "删", "改",
		"建", "保存", "复制", "粘贴", "截", "下载", "导出", "播放", "暂停", "登录",
		"然后", "再", "并且", "并", "给", "帮我做", "看看", "总结", "翻译",
	} {
		if strings.Contains(s, verb) {
			return false
		}
	}
	openPrefixes := []string{"帮我打开我的", "帮我打开", "请打开我的", "请打开", "打开我的", "打开", "切换到我的", "切换到", "切到我的", "切到", "切回我的", "切回", "启动我的", "启动"}
	for _, p := range openPrefixes {
		if strings.HasPrefix(s, p) {
			rest := strings.TrimSpace(strings.TrimPrefix(s, p))
			if rest != "" {
				return true
			}
		}
	}
	return false
}

func isInstructionEcho(typedText, instruction string) bool {
	norm := func(s string) string {
		s = strings.ToLower(strings.TrimSpace(s))
		s = strings.Trim(s, "。？！?!，, “”\"'‘’")
		return s
	}
	a, b := norm(typedText), norm(instruction)
	if a == "" || b == "" {
		return false
	}
	return a == b || strings.Contains(a, b) || strings.Contains(b, a)
}

func tryFastPathDecision(instruction string) (aiModelDecision, bool) {
	s := strings.TrimSpace(instruction)
	s = strings.Trim(s, "。？！?!，, ")
	if s == "" {
		return aiModelDecision{}, false
	}

	// 1. Instant exact single-step system / editing / navigation gestures (< 50ms, FinishAfter: true)
	switch s {
	case "往下滑", "向下滑", "向下滚动", "往下滚", "翻页", "下一页":
		return aiModelDecision{Thought: "快路径向下滚动", Status: "向下滚动", Summary: "已向下滚动", Risk: "low", Action: "scroll", DY: -520, FinishAfter: true}, true
	case "往上滑", "向上滑", "向上滚动", "往上滚", "上一页":
		return aiModelDecision{Thought: "快路径向上滚动", Status: "向上滚动", Summary: "已向上滚动", Risk: "low", Action: "scroll", DY: 520, FinishAfter: true}, true
	case "刷新", "刷新页面", "重新加载":
		return aiModelDecision{Thought: "快路径刷新页面", Status: "刷新当前页面", Summary: "已刷新页面", Risk: "low", Action: "hotkey", Keys: []string{"cmd", "r"}, FinishAfter: true}, true
	case "返回", "后退", "返回上一页":
		return aiModelDecision{Thought: "快路径返回上一页", Status: "返回上一页", Summary: "已返回上一页", Risk: "low", Action: "hotkey", Keys: []string{"cmd", "["}, FinishAfter: true}, true
	case "关闭标签页", "关掉这个网页", "关闭当前标签页", "关闭窗口", "关掉这个窗口", "关闭当前窗口", "关掉当前窗口", "关闭现在这个", "你关闭我现在这个", "关掉现在这个":
		return aiModelDecision{Thought: "快路径关闭当前标签/窗口", Status: "关闭当前标签/窗口", Summary: "已关闭当前窗口", Risk: "low", Action: "hotkey", Keys: []string{"cmd", "w"}, FinishAfter: true}, true
	case "新建标签页", "新开标签页", "开个新网页":
		return aiModelDecision{Thought: "快路径新建标签页", Status: "新建标签页", Summary: "已新建标签页", Risk: "low", Action: "hotkey", Keys: []string{"cmd", "t"}, FinishAfter: true}, true
	case "撤销", "撤回":
		return aiModelDecision{Thought: "快路径撤销", Status: "撤销上一步", Summary: "已撤销", Risk: "low", Action: "hotkey", Keys: []string{"cmd", "z"}, FinishAfter: true}, true
	case "回车", "按回车", "确认", "确定", "按确认":
		return aiModelDecision{Thought: "快路径按回车", Status: "按下回车", Summary: "已按回车", Risk: "low", Action: "hotkey", Keys: []string{"return"}, FinishAfter: true}, true
	case "按ESC", "按esc", "退出全屏", "关闭弹窗":
		return aiModelDecision{Thought: "快路径按 ESC", Status: "按下 ESC", Summary: "已按 ESC", Risk: "low", Action: "hotkey", Keys: []string{"escape"}, FinishAfter: true}, true
	case "全选":
		return aiModelDecision{Thought: "快路径全选", Status: "全选内容", Summary: "已全选", Risk: "low", Action: "hotkey", Keys: []string{"cmd", "a"}, FinishAfter: true}, true
	case "复制", "复制一下":
		return aiModelDecision{Thought: "快路径复制", Status: "复制选中内容", Summary: "已复制", Risk: "low", Action: "hotkey", Keys: []string{"cmd", "c"}, FinishAfter: true}, true
	case "粘贴", "粘贴一下":
		return aiModelDecision{Thought: "快路径粘贴", Status: "粘贴剪贴板内容", Summary: "已粘贴", Risk: "low", Action: "hotkey", Keys: []string{"cmd", "v"}, FinishAfter: true}, true
	case "保存", "保存一下":
		return aiModelDecision{Thought: "快路径保存", Status: "保存当前文档", Summary: "已保存", Risk: "low", Action: "hotkey", Keys: []string{"cmd", "s"}, FinishAfter: true}, true
	case "切换窗口", "换个窗口", "切个窗口", "切换应用":
		return aiModelDecision{Thought: "快路径切换窗口", Status: "切换前台应用", Summary: "已切换窗口", Risk: "low", Action: "hotkey", Keys: []string{"cmd", "tab"}, FinishAfter: true}, true
	case "最小化", "最小化窗口":
		return aiModelDecision{Thought: "快路径最小化窗口", Status: "最小化当前窗口", Summary: "已最小化窗口", Risk: "low", Action: "hotkey", Keys: []string{"cmd", "m"}, FinishAfter: true}, true
	case "放大", "放大一点":
		return aiModelDecision{Thought: "快路径放大", Status: "放大视图", Summary: "已放大", Risk: "low", Action: "hotkey", Keys: []string{"cmd", "="}, FinishAfter: true}, true
	case "缩小", "缩小一点":
		return aiModelDecision{Thought: "快路径缩小", Status: "缩小视图", Summary: "已缩小", Risk: "low", Action: "hotkey", Keys: []string{"cmd", "-"}, FinishAfter: true}, true
	case "静音", "关掉声音", "把声音关了":
		return aiModelDecision{Thought: "快路径系统静音", Status: "静音 Mac", Summary: "已静音", Risk: "low", Action: "system_volume", Text: "mute", FinishAfter: true}, true
	case "取消静音", "打开声音", "恢复声音":
		return aiModelDecision{Thought: "快路径取消静音", Status: "取消静音", Summary: "已恢复声音", Risk: "low", Action: "system_volume", Text: "unmute", FinishAfter: true}, true
	case "声音大一点", "调大音量", "音量大一点", "大点声":
		return aiModelDecision{Thought: "快路径调大音量", Status: "调大音量", Summary: "已调大音量", Risk: "low", Action: "system_volume", Text: "up", FinishAfter: true}, true
	case "声音小一点", "调小音量", "音量小一点", "小点声":
		return aiModelDecision{Thought: "快路径调小音量", Status: "调小音量", Summary: "已调小音量", Risk: "low", Action: "system_volume", Text: "down", FinishAfter: true}, true
	case "锁屏", "锁定屏幕", "把电脑锁了":
		return aiModelDecision{Thought: "快路径锁屏", Status: "锁定 Mac 屏幕", Summary: "已锁屏", Risk: "low", Action: "hotkey", Keys: []string{"ctrl", "cmd", "q"}, FinishAfter: true}, true
	case "回到桌面", "显示桌面":
		return aiModelDecision{Thought: "快路径显示桌面", Status: "切换到桌面", Summary: "已回到桌面", Risk: "low", Action: "open_app", App: "Finder", FinishAfter: true}, true
	case "切到副屏", "切换到副屏", "切换副屏", "切到第二个屏幕", "切换到第二个屏幕", "切到二号屏", "切到屏2", "切到2号屏", "看副屏":
		return aiModelDecision{Thought: "快路径切换远程多屏", Status: "切换到副屏（屏 2）", Summary: "已切换到副屏（屏 2）", Risk: "low", Action: "switch_display", Text: "2", FinishAfter: true}, true
	case "切到第三个屏幕", "切换到第三个屏幕", "切到三号屏", "切到屏3", "切到3号屏":
		return aiModelDecision{Thought: "快路径切换远程多屏", Status: "切换到屏 3", Summary: "已切换到屏 3", Risk: "low", Action: "switch_display", Text: "3", FinishAfter: true}, true
	case "切回主屏", "切到主屏", "切换到主屏", "切到第一个屏幕", "切到屏1", "切到1号屏", "回主屏":
		return aiModelDecision{Thought: "快路径切回主屏", Status: "切换回主屏", Summary: "已切回主屏", Risk: "low", Action: "switch_display", Text: "main", FinishAfter: true}, true
	case "切换屏幕", "换个屏幕", "下一个屏幕", "切到下一个屏幕", "切到右边屏幕", "切到右侧屏幕", "往右切屏":
		return aiModelDecision{Thought: "快路径切换下一块屏", Status: "切换到下一块屏幕", Summary: "已切换到下一块屏幕", Risk: "low", Action: "switch_display", Text: "next", FinishAfter: true}, true
	case "上一个屏幕", "切到上一个屏幕", "切到左边屏幕", "切到左侧屏幕", "往左切屏":
		return aiModelDecision{Thought: "快路径切换上一块屏", Status: "切换到上一块屏幕", Summary: "已切换到上一块屏幕", Risk: "low", Action: "switch_display", Text: "prev", FinishAfter: true}, true
	}

	// Do not fast-path compound multi-step commands.
	for _, multi := range []string{"然后", "再", "并且", "发给", "发送", "复制", "保存", "截图", "发消息", "回复", "登录", "下载", "导出"} {
		if strings.Contains(s, multi) {
			return aiModelDecision{}, false
		}
	}

	// 2. Instant single-app launch/switch (< 0.6s, FinishAfter: true), e.g. "打开微信" / "打开我的翻墙软件" / "把翻墙软件打开"
	openTarget := ""
	openPrefixes := []string{"你帮我打开我的", "你帮我打开", "帮我打开我的", "帮我打开", "请打开我的", "请打开", "你打开我的", "你打开", "打开我的", "打开", "开一下我的", "开一下", "启动我的", "启动", "切换到", "切到", "切回"}
	for _, p := range openPrefixes {
		if strings.HasPrefix(s, p) {
			openTarget = strings.TrimSpace(strings.TrimPrefix(s, p))
			break
		}
	}
	if openTarget == "" && strings.HasSuffix(s, "打开") {
		cand := strings.TrimSuffix(s, "打开")
		for _, p := range []string{"你帮我把我的", "帮我把我的", "请把我的", "你把我的", "把我的", "你帮我把", "帮我把", "请把", "你把", "把"} {
			if strings.HasPrefix(cand, p) {
				openTarget = strings.TrimSpace(strings.TrimPrefix(cand, p))
				break
			}
		}
	}
	if openTarget != "" {
		// Exact known app alias or dynamic installed /Applications match
		if mapped, ok := lookupKnownAppAlias(openTarget); ok {
			return aiModelDecision{
				Thought:     "快路径精准直开本机应用",
				Status:      "打开 " + mapped,
				Summary:     "已打开 " + mapped,
				Risk:        "low",
				Action:      "open_app",
				App:         mapped,
				FinishAfter: true,
			}, true
		}
		if matched, ok := matchInstalledMacApp(openTarget); ok {
			return aiModelDecision{
				Thought:     "快路径匹配本机已安装应用",
				Status:      "打开 " + matched,
				Summary:     "已打开 " + matched,
				Risk:        "low",
				Action:      "open_app",
				App:         matched,
				FinishAfter: true,
			}, true
		}
		// Exact known popular site match
		siteMap := map[string]string{
			"百度":       "https://www.baidu.com",
			"谷歌":       "https://www.google.com",
			"google":   "https://www.google.com",
			"知乎":       "https://www.zhihu.com",
			"b站":       "https://www.bilibili.com",
			"哔哩哔哩":     "https://www.bilibili.com",
			"bilibili": "https://www.bilibili.com",
			"github":   "https://github.com",
			"小红书":      "https://www.xiaohongshu.com",
			"youtube":  "https://www.youtube.com",
			"淘宝":       "https://www.taobao.com",
			"京东":       "https://www.jd.com",
		}
		if siteURL, ok := siteMap[strings.ToLower(openTarget)]; ok {
			return aiModelDecision{
				Thought:     "快路径直达常用网站",
				Status:      "打开 " + openTarget,
				Summary:     "已打开 " + openTarget,
				Risk:        "low",
				Action:      "open_url",
				App:         "Google Chrome",
				URL:         siteURL,
				FinishAfter: true,
			}, true
		}
	}

	// 3. One-shot browser search (opens search results in 1s, then 1 VLM check summarizes the answer!),
	// e.g. "打开我的谷歌浏览器查一下杭州明天的天气" or "帮我搜一下苹果最新股价"
	browserAliases := []struct {
		key string
		app string
	}{
		{"谷歌浏览器", "Google Chrome"},
		{"google chrome", "Google Chrome"},
		{"chrome", "Google Chrome"},
		{"safari浏览器", "Safari"},
		{"safari", "Safari"},
		{"浏览器", "Google Chrome"},
	}
	lower := strings.ToLower(s)
	matchedApp := ""
	rest := s
	for _, b := range browserAliases {
		if idx := strings.Index(lower, b.key); idx >= 0 {
			matchedApp = b.app
			rest = strings.TrimSpace(s[idx+len(b.key):])
			break
		}
	}
	useBaidu := strings.Contains(s, "百度")
	searchPrefixes := []string{
		"用百度查一下", "用百度搜一下", "用百度搜索", "百度一下", "百度查一下", "百度搜一下", "百度搜索",
		"帮我查一下", "帮我搜一下", "帮我搜索", "帮我查", "帮我搜",
		"查询一下", "搜索一下", "查一下", "搜一下", "查询", "搜索", "查", "搜",
	}
	query := ""
	for _, p := range searchPrefixes {
		if strings.HasPrefix(rest, p) {
			query = strings.TrimSpace(strings.TrimPrefix(rest, p))
			break
		}
	}
	query = strings.Trim(query, "。？！?!，, ")
	if query != "" && len([]rune(query)) <= 60 {
		// Avoid stealing non-web local lookup instructions like "查一下桌面文件" or "查一下微信记录"
		for _, localWord := range []string{"桌面", "文件", "微信", "备忘录", "邮件", "相册", "照片", "终端", "代码"} {
			if strings.Contains(query, localWord) {
				return aiModelDecision{}, false
			}
		}
		if matchedApp == "" {
			matchedApp = "Google Chrome"
		}
		searchURL := "https://www.google.com/search?q=" + url.QueryEscape(query)
		if useBaidu {
			searchURL = "https://www.baidu.com/s?wd=" + url.QueryEscape(query)
		}
		return aiModelDecision{
			Thought: "直达浏览器搜索，免去逐框点击",
			Status:  "直接搜索：" + query,
			Risk:    "low",
			Action:  "open_url",
			App:     matchedApp,
			URL:     searchURL,
		}, true
	}
	return aiModelDecision{}, false
}

func formatDecisionArgs(dec aiModelDecision) string {
	var parts []string
	if dec.App != "" {
		parts = append(parts, fmt.Sprintf("app=%q", dec.App))
	}
	if dec.URL != "" {
		parts = append(parts, fmt.Sprintf("url=%q", dec.URL))
	}
	if dec.X != nil && dec.Y != nil {
		parts = append(parts, fmt.Sprintf("xy=(%.0f,%.0f)", *dec.X, *dec.Y))
	}
	if dec.Text != "" {
		parts = append(parts, fmt.Sprintf("text=%q", dec.Text))
	}
	if dec.Enter {
		parts = append(parts, "enter=true")
	}
	if len(dec.Keys) > 0 {
		parts = append(parts, fmt.Sprintf("keys=%v", dec.Keys))
	}
	if len(parts) == 0 {
		return "-"
	}
	return strings.Join(parts, ",")
}

func shouldClickBeforeType(dec aiModelDecision) bool {
	if dec.X == nil || dec.Y == nil {
		return false
	}
	// Guard against LLMs filling zero-value coordinates (0, 0) when no click was intended.
	if *dec.X <= 0 && *dec.Y <= 0 {
		return false
	}
	// Guard against LLMs copying placeholder (500, 500) when thought explicitly says input is already focused.
	if *dec.X == 500 && *dec.Y == 500 {
		t := dec.Thought
		if strings.Contains(t, "焦点") || strings.Contains(t, "已激活") || strings.Contains(t, "已聚焦") || strings.Contains(t, "focused") {
			return false
		}
	}
	return true
}

func (op *aiOperator) executeAction(ctx context.Context, dec aiModelDecision, snap aiSnapshotResp) (string, error) {
	action := strings.ToLower(strings.TrimSpace(dec.Action))
	fullScreen := !snap.Cropped
	switch action {
	case "open_app":
		appName := resolveMacAppName(dec.App)
		if appName == "" {
			return "", fmt.Errorf("missing app name")
		}
		cmd := exec.CommandContext(ctx, "/usr/bin/open", "-a", appName)
		if out, err := cmd.CombinedOutput(); err != nil {
			return "", fmt.Errorf("open -a %s: %v (%s)", appName, err, strings.TrimSpace(string(out)))
		}
		// Reliably raise & activate the app on macOS 14+ (and fit to slice if portrait)
		ab, _ := json.Marshal(map[string]any{
			"type": "ai_activate_app",
			"app":  appName,
		})
		op.sess.sendHelper(ab)
		if snap.IsPortraitSlice {
			if sleepCtx(ctx, 420*time.Millisecond) {
				op.sess.sendHelper([]byte(`{"type":"ai_fit_window"}`))
			}
		}
		return "已打开并置顶 " + appName, nil

	case "open_url":
		rawURL := strings.TrimSpace(dec.URL)
		if rawURL == "" {
			return "", fmt.Errorf("missing url")
		}
		if !strings.HasPrefix(rawURL, "http://") && !strings.HasPrefix(rawURL, "https://") {
			rawURL = "https://" + rawURL
		}
		args := []string{rawURL}
		targetApp := resolveMacAppName(dec.App)
		if targetApp != "" {
			args = []string{"-a", targetApp, rawURL}
		}
		cmd := exec.CommandContext(ctx, "/usr/bin/open", args...)
		if out, err := cmd.CombinedOutput(); err != nil {
			return "", fmt.Errorf("open url: %v (%s)", err, strings.TrimSpace(string(out)))
		}
		if targetApp != "" {
			ab, _ := json.Marshal(map[string]any{
				"type": "ai_activate_app",
				"app":  targetApp,
			})
			op.sess.sendHelper(ab)
		}
		if snap.IsPortraitSlice {
			if sleepCtx(ctx, 450*time.Millisecond) {
				op.sess.sendHelper([]byte(`{"type":"ai_fit_window"}`))
			}
		}
		return "已直达网址 " + rawURL, nil

	case "click", "double_click", "right_click":
		nx, ny := normalizedCoord(dec.X, dec.Y)
		if nx == nil || ny == nil {
			return "", fmt.Errorf("missing x/y for %s", action)
		}
		btn := 0
		clicks := 1
		if action == "double_click" {
			clicks = 2
		} else if action == "right_click" {
			btn = 2
		}
		b, _ := json.Marshal(map[string]any{
			"type":        "ai_click",
			"x":           *nx,
			"y":           *ny,
			"full_screen": fullScreen,
			"button":      btn,
			"clicks":      clicks,
			"label":       strings.TrimSpace(dec.Status),
		})
		op.sess.sendHelper(b)
		return fmt.Sprintf("点击 (%.0f, %.0f)", *dec.X, *dec.Y), nil

	case "drag":
		nx1, ny1 := normalizedCoord(dec.X, dec.Y)
		nx2, ny2 := normalizedCoord(dec.X2, dec.Y2)
		if nx1 == nil || ny1 == nil || nx2 == nil || ny2 == nil {
			return "", fmt.Errorf("missing drag coordinates")
		}
		b, _ := json.Marshal(map[string]any{
			"type":        "ai_drag",
			"x1":          *nx1,
			"y1":          *ny1,
			"x2":          *nx2,
			"y2":          *ny2,
			"full_screen": fullScreen,
		})
		op.sess.sendHelper(b)
		return "已拖拽", nil

	case "scroll":
		payload := map[string]any{
			"type":        "ai_scroll",
			"dx":          dec.DX,
			"dy":          dec.DY,
			"full_screen": fullScreen,
		}
		if dec.DY == 0 && dec.DX == 0 {
			payload["dy"] = -360
		}
		if nx, ny := normalizedCoord(dec.X, dec.Y); nx != nil && ny != nil {
			payload["x"] = *nx
			payload["y"] = *ny
		}
		b, _ := json.Marshal(payload)
		op.sess.sendHelper(b)
		return fmt.Sprintf("滚动 dy=%d", payload["dy"]), nil

	case "type":
		payload := map[string]any{
			"type":        "ai_type",
			"text":        dec.Text,
			"enter":       dec.Enter,
			"full_screen": fullScreen,
			"label":       strings.TrimSpace(dec.Status),
		}
		clickedStr := ""
		if shouldClickBeforeType(dec) {
			if nx, ny := normalizedCoord(dec.X, dec.Y); nx != nil && ny != nil {
				payload["x"] = *nx
				payload["y"] = *ny
				clickedStr = fmt.Sprintf(" @ (%.0f,%.0f)", *dec.X, *dec.Y)
			}
		}
		b, _ := json.Marshal(payload)
		op.sess.sendHelper(b)
		enterTag := ""
		if dec.Enter {
			enterTag = "+Enter"
		}
		return fmt.Sprintf("输入 %q%s%s", dec.Text, enterTag, clickedStr), nil

	case "hotkey", "key":
		keys := dec.Keys
		if len(keys) == 0 && dec.Text != "" {
			keys = []string{dec.Text}
		}
		if len(keys) == 0 {
			return "", fmt.Errorf("missing keys for hotkey")
		}
		hb, _ := json.Marshal(map[string]any{
			"type": "ai_hotkey",
			"keys": keys,
		})
		op.sess.sendHelper(hb)
		return "快捷键 " + strings.Join(keys, "+"), nil

	case "switch_display":
		arg := strings.ToLower(strings.TrimSpace(dec.Text))
		payload := map[string]any{"type": "ai_switch_display"}
		switch arg {
		case "main", "prev", "next":
			payload["direction"] = arg
		default:
			if idx, err := strconv.Atoi(arg); err == nil && idx >= 1 {
				payload["index"] = idx
			} else {
				payload["direction"] = "next"
			}
		}
		b, _ := json.Marshal(payload)
		op.sess.sendHelper(b)
		return "已切换远程屏幕 (" + arg + ")", nil

	case "wait":
		ms := dec.MS
		if ms <= 0 {
			ms = 800
		}
		if ms > 3000 {
			ms = 3000
		}
		sleepCtx(ctx, time.Duration(ms)*time.Millisecond)
		return fmt.Sprintf("等待 %dms", ms), nil

	case "system_volume":
		mode := strings.ToLower(strings.TrimSpace(dec.Text))
		var script string
		switch mode {
		case "mute":
			script = "set volume with output muted"
		case "unmute":
			script = "set volume without output muted"
		case "up":
			script = "set cur to output volume of (get volume settings)\nset volume output volume (cur + 15) without output muted"
		case "down":
			script = "set cur to output volume of (get volume settings)\nif cur < 15 then set cur to 15\nset volume output volume (cur - 15)"
		default:
			return "", fmt.Errorf("unknown volume mode: %s", mode)
		}
		cmd := exec.CommandContext(ctx, "/usr/bin/osascript", "-e", script)
		if out, err := cmd.CombinedOutput(); err != nil {
			return "", fmt.Errorf("volume control failed: %v (%s)", err, strings.TrimSpace(string(out)))
		}
		return "系统音量：" + mode, nil

	default:
		return "", fmt.Errorf("unsupported action: %s", action)
	}
}

func listInstalledMacApps() []string {
	home, _ := os.UserHomeDir()
	dirs := []string{"/Applications", "/System/Applications"}
	if home != "" {
		dirs = append(dirs, filepath.Join(home, "Applications"))
	}
	seen := make(map[string]bool)
	var out []string
	for _, dir := range dirs {
		entries, err := os.ReadDir(dir)
		if err != nil {
			continue
		}
		for _, e := range entries {
			name := e.Name()
			if !strings.HasSuffix(name, ".app") {
				continue
			}
			appName := strings.TrimSuffix(name, ".app")
			key := strings.ToLower(appName)
			if seen[key] {
				continue
			}
			seen[key] = true
			out = append(out, appName)
		}
	}
	return out
}

func findInstalledAppByCandidates(candidates []string) string {
	installed := listInstalledMacApps()
	if len(installed) == 0 {
		return ""
	}
	byLower := make(map[string]string, len(installed))
	for _, app := range installed {
		byLower[strings.ToLower(app)] = app
	}
	for _, cand := range candidates {
		if hit, ok := byLower[strings.ToLower(cand)]; ok {
			return hit
		}
	}
	// Substring fallback for variants like "Clash Verge Rev"
	for _, cand := range candidates {
		lc := strings.ToLower(cand)
		for _, app := range installed {
			if strings.Contains(strings.ToLower(app), lc) {
				return app
			}
		}
	}
	return ""
}

func matchInstalledMacApp(raw string) (string, bool) {
	q := strings.ToLower(strings.TrimSpace(raw))
	if q == "" || len([]rune(q)) < 2 {
		return "", false
	}
	installed := listInstalledMacApps()
	for _, app := range installed {
		if strings.ToLower(app) == q {
			return app, true
		}
	}
	// Prefix or compact match (e.g. "clashverge" -> "Clash Verge")
	compactQ := strings.ReplaceAll(q, " ", "")
	for _, app := range installed {
		la := strings.ToLower(app)
		if strings.ReplaceAll(la, " ", "") == compactQ {
			return app, true
		}
	}
	for _, app := range installed {
		la := strings.ToLower(app)
		if strings.HasPrefix(la, q) || strings.HasPrefix(strings.ReplaceAll(la, " ", ""), compactQ) {
			return app, true
		}
	}
	return "", false
}

func lookupKnownAppAlias(raw string) (string, bool) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", false
	}
	lower := strings.ToLower(s)

	// Dynamic category lookup: proxy / VPN / scientific internet software -> resolves the actual installed client on this Mac!
	proxyKeys := []string{"翻墙软件", "翻墙", "梯子", "梯子软件", "代理软件", "代理", "科学上网", "科学上网软件", "vpn", "小猫咪", "猫咪", "clash", "clash verge"}
	for _, pk := range proxyKeys {
		if lower == pk {
			if found := findInstalledAppByCandidates([]string{
				"Clash Verge", "Clash Verge Rev", "ClashX Pro", "ClashX", "Clash Nyanpasu",
				"FlClash", "Mihomo Party", "Surge", "Stash", "Quantumult X",
				"Shadowrocket", "v2rayN", "V2rayU", "Nekoray", "Hiddify", "Sing-box", "Tailscale",
			}); found != "" {
				return found, true
			}
		}
	}

	aliases := map[string]string{
		"微信":              "WeChat",
		"wechat":          "WeChat",
		"浏览器":             "Google Chrome",
		"谷歌浏览器":           "Google Chrome",
		"硅谷浏览器":           "Google Chrome",
		"谷歌":              "Google Chrome",
		"chrome":          "Google Chrome",
		"safari":          "Safari",
		"访达":              "Finder",
		"文件":              "Finder",
		"finder":          "Finder",
		"备忘录":             "Notes",
		"notes":           "Notes",
		"终端":              "Terminal",
		"terminal":        "Terminal",
		"iterm":           "iTerm",
		"iterm2":          "iTerm",
		"设置":              "System Settings",
		"系统设置":            "System Settings",
		"邮件":              "Mail",
		"日历":              "Calendar",
		"音乐":              "Music",
		"钉钉":              "DingTalk",
		"飞书":              "Lark",
		"企业微信":            "企业微信",
		"计算器":             "Calculator",
		"照片":              "Photos",
		"提醒事项":            "Reminders",
		"xcode":           "Xcode",
		"反重力":             "Antigravity",
		"谷歌反重力":           "Antigravity",
		"google反重力":       "Antigravity",
		"google antigravity": "Antigravity",
		"antigravity":     "Antigravity",
		"agy":             "Antigravity",
		"codex":           "Codex",
		"opencode":        "OpenCode",
		"claude":          "Claude",
		"chatgpt":         "ChatGPT",
		"gemini":          "Gemini",
		"cursor":          "Cursor",
		"vscode":          "Visual Studio Code",
		"剪映":              "JianyingPro",
		"腾讯会议":            "TencentMeeting",
		"网易云音乐":           "NeteaseMusic",
		"wps":             "wpsoffice",
		"词典":              "Easydict",
		"翻译":              "Easydict",
		"翻译软件":            "Easydict",
		"远程软件":            "MyRemote",
		"悠悠远程":            "UURemote",
		"uu远程":            "UURemote",
	}
	if mapped, ok := aliases[lower]; ok {
		return mapped, true
	}
	if mapped, ok := aliases[s]; ok {
		return mapped, true
	}
	return "", false
}

func resolveMacAppName(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if mapped, ok := lookupKnownAppAlias(s); ok {
		return mapped
	}
	if s == "谷歌" {
		return "Google Chrome"
	}
	return s
}

func (op *aiOperator) queryVisionDecision(
	ctx context.Context,
	endpoints []aiVisionEndpoint,
	instruction string,
	snap aiSnapshotResp,
	history []string,
	step int,
	stagnantCount int,
	bounceWarning string,
	latestSteer string,
) (aiModelDecision, string, error) {
	viewDesc := "当前 Mac 主屏幕的完整画面"
	if snap.Cropped {
		viewDesc = "手机竖屏模式下的当前前台窗口区域画面（所有坐标 0-1000 均对应此截图本身）"
	}

	systemPrompt := `你是运行在用户 Mac 电脑上的“语音/文字远程操控副驾驶（macOS GUI Agent）”。
用户通过手机下发了一个操作指令，你要看着当前 Mac 截图，用**最少步数**精准替用户完成任务。

【坐标系与截图说明】
- 截图内容：` + viewDesc + `。
- 所有坐标 (x, y) 均使用 0 到 1000 的归一化整数：左上角 (0, 0)，右下角 (1000, 1000)。仅在确实需要点击某个明确元素时才提供 x、y，**禁止填写随意猜测或占位坐标**！

【可用动作 action（每次只能返回一个最合适的动作；严禁输出与当前动作无关的多余字段）】
1. open_url（网页搜索/查天气/打开网站唯一首选，一步直达！）：参数 url（完整 https:// 链接），可选 app（如 "Google Chrome" 或 "Safari"）。
   - 重要：只要用户意图包含查天气、搜资料、看新闻或打开网页，即使原话包含“打开谷歌浏览器/Safari”，也必须直接用 open_url 带上 app 一步完成（例如 {"thought":"用Chrome直接搜索天气","status":"用Chrome查杭州天气","risk":"low","action":"open_url","app":"Google Chrome","url":"https://www.google.com/search?q=杭州明天的天气"}），禁止先 open_app 再手动点搜索框！
2. open_app（用于非网页查询类的桌面应用启动/切换，如微信、备忘录、访达、系统设置、终端等；绝不要用 Spotlight 或 Launchpad 绕弯！）：参数 app（如 "WeChat"、"Notes"、"Finder"、"System Settings"、"Terminal"）。若目标应用已是【当前前台应用】，绝不要重复 open_app！
3. click / double_click / right_click：鼠标点击。必填 x, y (0-1000)。
4. type：输入中文或英文文字。参数 text，以及 enter: true/false（搜索或发消息提交时设为 true）。
   - **关键规则**：如果目标输入框已经聚焦（有光标/已选中，或刚按过 cmd+l / cmd+f / cmd+k），**必须省略 x 和 y**，绝不要传 x/y 以免误点其他窗口！只有需要点击某个未聚焦的输入框时才传该输入框中心的精确 x, y。
5. hotkey：发送快捷键（macOS 优先用 cmd）。参数 keys，例如 ["cmd","l"]、["cmd","k"]、["cmd","f"]、["cmd","w"]、["enter"]、["esc"]、["backspace"]。
6. scroll：滚动页面。参数 dy（负数向下滚如 -420，正数向上滚如 420），可选 dx、x、y。
7. drag：拖拽。参数 x, y, x2, y2 (0-1000)。
8. wait：等待页面加载。参数 ms (300-2500)。
9. switch_display：远程 Mac 接了多块显示器时切换当前屏幕。参数 text 填 "main" / "next" / "prev" 或屏幕序号 "1" / "2" / "3"。
10. done：确认从最新截图中任务已经完成！参数 summary（简短中文汇报结果，<=28字）。
11. fail：确实无法完成时退出。参数 summary（说明原因，<=28字）。

【原则与安全护栏】
- 极速优先：能用 open_url 一步查出结果的绝不绕弯；浏览器切网址优先 open_url 或 hotkey ["cmd","l"]。
- **严禁复读指令**：如果用户只是说“打开/切到某应用”（如“打开反重力”“打开微信”），一旦目标应用已打开并处于前台，必须立刻返回 done！绝对禁止把用户的“打开XX”原话输入到该应用的聊天框或输入框里！
- **严禁张冠李戴乱开无关软件**：当用户要求打开某个软件或某类软件（如翻墙软件/代理/梯子/办公软件等）时，必须从【已运行应用】或【本机已安装应用】中匹配真正对应的应用（例如翻墙/代理对应 Clash Verge、ClashX、Surge、V2rayU 等）；**绝不允许随便找一个名字不相关的应用（例如 Antigravity）冒充打开**！如果本机列表中确实没有对应应用，必须直接返回 action: "fail" 如实告知用户未找到！
- 严格观察最新截图判断上一步是否生效，不要重复无效操作，也不要连续超过 2 次返回 wait。
- 涉及对外发消息点击最终发送、付款/转账、删除文件、清空、关机等高风险操作时，必须设 "risk": "high" 并写清 "risk_reason"（让用户在手机确认后再点）。普通浏览、打开软件、搜索、输入草稿均为 "risk": "low"。
- 只输出一个合法 JSON 对象，不要输出任何额外解释，且不要填写当前 action 不需要的字段（尤其不要给 type/open_app/open_url/hotkey 填默认 x/y）。

最小 JSON 示例：
- 打开网址/搜索：{"thought":"...","status":"...","risk":"low","action":"open_url","app":"Google Chrome","url":"https://..."}
- 已有焦点输入并回车：{"thought":"...","status":"...","risk":"low","action":"type","text":"...","enter":true}
- 点击并输入：{"thought":"...","status":"...","risk":"low","action":"type","x":420,"y":310,"text":"...","enter":true}
- 完成：{"thought":"...","status":"已完成","risk":"low","action":"done","summary":"..."}`

	var userText strings.Builder
	userText.WriteString(fmt.Sprintf("【用户指令】%s\n", instruction))
	if strings.TrimSpace(latestSteer) != "" {
		userText.WriteString(fmt.Sprintf("【用户刚插话纠偏（最高优先级，必须立刻按此新方向执行）】%s\n", strings.TrimSpace(latestSteer)))
	}
	userText.WriteString(fmt.Sprintf("【当前进度】第 %d / %d 步\n", step, aiMaxStepsDefault))
	if snap.FrontApp != "" {
		userText.WriteString(fmt.Sprintf("【当前前台应用】%s\n", snap.FrontApp))
	}
	if len(snap.RunningApps) > 0 {
		userText.WriteString(fmt.Sprintf("【已运行应用】%s\n", strings.Join(snap.RunningApps, "、")))
	}
	if installedApps := listInstalledMacApps(); len(installedApps) > 0 {
		if len(installedApps) > 60 {
			installedApps = installedApps[:60]
		}
		userText.WriteString(fmt.Sprintf("【本机已安装应用】%s\n", strings.Join(installedApps, "、")))
	}
	if len(snap.Displays) > 1 {
		var parts []string
		for _, d := range snap.Displays {
			tag := fmt.Sprintf("屏%d", d.Index)
			if d.Main {
				tag += "(主屏)"
			}
			if d.Active {
				tag += "[当前]"
			}
			parts = append(parts, tag)
		}
		userText.WriteString(fmt.Sprintf("【远程多屏状态】共 %d 块显示器：%s（可用 switch_display 切换查看其他屏幕）\n", len(snap.Displays), strings.Join(parts, "、")))
	}
	if len(snap.UIElements) > 0 {
		userText.WriteString("【前台可交互控件精确坐标（0-1000，点击按钮或输入框时优先直接采用以下精确坐标）】\n")
		limit := len(snap.UIElements)
		if limit > 35 {
			limit = 35
		}
		for _, el := range snap.UIElements[:limit] {
			userText.WriteString(fmt.Sprintf("- [%s] %q -> (%d, %d)\n", el.Role, el.Label, el.NX, el.NY))
		}
	}
	if len(history) > 0 {
		start := 0
		if len(history) > 8 {
			start = len(history) - 8
		}
		userText.WriteString("【已执行步骤】\n")
		for _, h := range history[start:] {
			userText.WriteString("- " + h + "\n")
		}
	}
	if bounceWarning != "" {
		userText.WriteString("【纠错警告】" + bounceWarning + "\n")
	}
	if stagnantCount >= 1 {
		userText.WriteString("【注意】上一步执行后屏幕画面几乎无变化，请仔细核对截图，调整点击位置或换用快捷键/open_url。\n")
	}
	userText.WriteString("请观察最新截图并输出下一步的严格 JSON：")

	var lastErr error
	for _, ep := range endpoints {
		if ctx.Err() != nil {
			return aiModelDecision{}, "", ctx.Err()
		}
		dec, err := op.callSingleVisionEndpoint(ctx, ep, systemPrompt, userText.String(), snap.ImageB64)
		if err == nil {
			return dec, ep.Model, nil
		}
		log.Printf("[ai-op] endpoint %s (%s) failed: %v", ep.Name, ep.Model, err)
		lastErr = err
	}
	return aiModelDecision{}, "", lastErr
}

func (op *aiOperator) callSingleVisionEndpoint(
	ctx context.Context,
	ep aiVisionEndpoint,
	systemPrompt, userPrompt, imageB64 string,
) (aiModelDecision, error) {
	reqBody := map[string]any{
		"model":       ep.Model,
		"temperature": 0.1,
		"max_tokens":  450,
		"messages": []map[string]any{
			{
				"role":    "system",
				"content": systemPrompt,
			},
			{
				"role": "user",
				"content": []map[string]any{
					{"type": "text", "text": userPrompt},
					{"type": "image_url", "image_url": map[string]string{
						"url": "data:image/jpeg;base64," + imageB64,
					}},
				},
			},
		},
	}

	rawBody, err := json.Marshal(reqBody)
	if err != nil {
		return aiModelDecision{}, err
	}

	url := strings.TrimRight(ep.BaseURL, "/") + "/chat/completions"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(rawBody))
	if err != nil {
		return aiModelDecision{}, err
	}
	req.Header.Set("Content-Type", "application/json")
	if ep.APIKey != "" {
		req.Header.Set("Authorization", "Bearer "+ep.APIKey)
	}

	resp, err := op.httpClient.Do(req)
	if err != nil {
		return aiModelDecision{}, err
	}
	defer resp.Body.Close()

	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, 2*1024*1024))
	if err != nil {
		return aiModelDecision{}, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		msg := strings.TrimSpace(string(respBytes))
		if len(msg) > 200 {
			msg = msg[:200]
		}
		return aiModelDecision{}, fmt.Errorf("HTTP %d: %s", resp.StatusCode, msg)
	}

	var parsed struct {
		Choices []struct {
			Message struct {
				Content string `json:"content"`
			} `json:"message"`
		} `json:"choices"`
	}
	if err := json.Unmarshal(respBytes, &parsed); err != nil {
		return aiModelDecision{}, err
	}
	if len(parsed.Choices) == 0 {
		return aiModelDecision{}, fmt.Errorf("empty model response")
	}
	content := strings.TrimSpace(parsed.Choices[0].Message.Content)
	jsonStr := extractJSONObject(content)
	if jsonStr == "" {
		return aiModelDecision{}, fmt.Errorf("model returned non-JSON: %.120s", content)
	}
	var dec aiModelDecision
	if err := json.Unmarshal([]byte(jsonStr), &dec); err != nil {
		return aiModelDecision{}, fmt.Errorf("parse decision JSON: %v (raw=%.160s)", err, jsonStr)
	}
	if strings.TrimSpace(dec.Action) == "" {
		return aiModelDecision{}, fmt.Errorf("empty action in decision")
	}
	return dec, nil
}

func extractJSONObject(s string) string {
	s = strings.TrimSpace(s)
	// Strip markdown fences if present
	if idx := strings.Index(s, "```"); idx >= 0 {
		if end := strings.LastIndex(s, "```"); end > idx+3 {
			inner := s[idx+3 : end]
			if nl := strings.IndexByte(inner, '\n'); nl >= 0 && strings.HasPrefix(strings.TrimSpace(inner[:nl]), "json") {
				inner = inner[nl+1:]
			}
			s = strings.TrimSpace(inner)
		}
	}
	start := strings.IndexByte(s, '{')
	end := strings.LastIndexByte(s, '}')
	if start >= 0 && end > start {
		return s[start : end+1]
	}
	return ""
}

func discoverVisionEndpoints() []aiVisionEndpoint {
	env := loadEnvHints()
	var list []aiVisionEndpoint

	// 1. Explicit override via MYREMOTE_AI_*
	if customKey := env["MYREMOTE_AI_API_KEY"]; customKey != "" {
		base := env["MYREMOTE_AI_BASE_URL"]
		if base == "" {
			base = "https://api.siliconflow.cn/v1"
		}
		model := env["MYREMOTE_AI_MODEL"]
		if model == "" {
			model = "Qwen/Qwen3-VL-30B-A3B-Instruct"
		}
		list = append(list, aiVisionEndpoint{
			Name:    "custom",
			BaseURL: base,
			APIKey:  customKey,
			Model:   model,
		})
	}

	// 2. SiliconFlow Qwen3-VL family (verified fast + native 0-1000 GUI grounding)
	if sfKey := env["SILICONFLOW_API_KEY"]; sfKey != "" {
		list = append(list,
			aiVisionEndpoint{
				Name:    "siliconflow-30b-a3b",
				BaseURL: "https://api.siliconflow.cn/v1",
				APIKey:  sfKey,
				Model:   "Qwen/Qwen3-VL-30B-A3B-Instruct",
			},
			aiVisionEndpoint{
				Name:    "siliconflow-32b",
				BaseURL: "https://api.siliconflow.cn/v1",
				APIKey:  sfKey,
				Model:   "Qwen/Qwen3-VL-32B-Instruct",
			},
			aiVisionEndpoint{
				Name:    "siliconflow-8b",
				BaseURL: "https://api.siliconflow.cn/v1",
				APIKey:  sfKey,
				Model:   "Qwen/Qwen3-VL-8B-Instruct",
			},
		)
	}

	// 3. Local Ollama offline fallback
	list = append(list, aiVisionEndpoint{
		Name:    "ollama-local",
		BaseURL: "http://127.0.0.1:11434/v1",
		APIKey:  "ollama",
		Model:   "qwen2.5vl:3b",
	})

	return list
}

func loadEnvHints() map[string]string {
	out := make(map[string]string)
	for _, k := range []string{
		"MYREMOTE_AI_BASE_URL", "MYREMOTE_AI_API_KEY", "MYREMOTE_AI_MODEL",
		"SILICONFLOW_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY",
	} {
		if v := strings.TrimSpace(os.Getenv(k)); v != "" {
			out[k] = v
		}
	}

	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return out
	}

	files := []string{
		filepath.Join(home, ".config", "myremote-ai.env"),
		filepath.Join(home, ".dsh", "env.sh"),
		filepath.Join(home, ".config", "deepseek", "env"),
	}
	for _, p := range files {
		f, err := os.Open(p)
		if err != nil {
			continue
		}
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			line := strings.TrimSpace(sc.Text())
			if line == "" || strings.HasPrefix(line, "#") {
				continue
			}
			if strings.HasPrefix(line, "export ") {
				line = strings.TrimSpace(strings.TrimPrefix(line, "export "))
			}
			eq := strings.IndexByte(line, '=')
			if eq <= 0 {
				continue
			}
			k := strings.TrimSpace(line[:eq])
			v := strings.TrimSpace(line[eq+1:])
			v = strings.Trim(v, `"'`)
			if k != "" && v != "" {
				if _, exists := out[k]; !exists {
					out[k] = v
				}
			}
		}
		_ = f.Close()
	}
	return out
}
