package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"image"
	"image/color"
	"image/jpeg"
	"os"
	"os/exec"
	"testing"
	"time"
)

func TestAIOperatorHelpers(t *testing.T) {
	if got := resolveMacAppName("微信"); got != "WeChat" {
		t.Fatalf("expected WeChat, got %q", got)
	}
	if got := resolveMacAppName("谷歌浏览器"); got != "Google Chrome" {
		t.Fatalf("expected Google Chrome, got %q", got)
	}
	raw := "```json\n{\"action\":\"open_app\",\"app\":\"WeChat\",\"status\":\"打开微信\",\"risk\":\"low\"}\n```"
	extracted := extractJSONObject(raw)
	if extracted == "" || extracted[0] != '{' {
		t.Fatalf("failed to extract JSON: %q", extracted)
	}
	if !isHeuristicHighRisk(aiModelDecision{Status: "点击确认付款"}) {
		t.Fatalf("expected payment to be flagged high risk")
	}
	if isHeuristicHighRisk(aiModelDecision{Status: "打开浏览器搜索天气"}) {
		t.Fatalf("unexpected high risk on safe browse action")
	}

	// Verify placeholder coordinate guard for type action
	zero, fiveHundred, realX, realY := 0.0, 500.0, 240.0, 310.0
	if shouldClickBeforeType(aiModelDecision{Action: "type", X: &zero, Y: &zero, Text: "hi"}) {
		t.Fatalf("should NOT click (0,0) before type")
	}
	if shouldClickBeforeType(aiModelDecision{Action: "type", X: &fiveHundred, Y: &fiveHundred, Thought: "当前焦点在搜索框", Text: "杭州天气"}) {
		t.Fatalf("should NOT click placeholder (500,500) when thought says input is already focused")
	}
	if !shouldClickBeforeType(aiModelDecision{Action: "type", X: &realX, Y: &realY, Thought: "点击输入框", Text: "杭州天气"}) {
		t.Fatalf("expected click before type on explicit non-placeholder coordinates")
	}

	// Verify one-shot fast-path for browser search, instant app launch, and gestures
	fp, ok := tryFastPathDecision("打开我的谷歌浏览器查一下杭州明天的天气")
	if !ok || fp.Action != "open_url" || fp.App != "Google Chrome" || fp.FinishAfter {
		t.Fatalf("expected fast-path open_url for Google Chrome weather query, got ok=%v dec=%+v", ok, fp)
	}
	fp2, ok2 := tryFastPathDecision("打开微信")
	if !ok2 || fp2.Action != "open_app" || fp2.App != "WeChat" || !fp2.FinishAfter {
		t.Fatalf("expected instant open_app fast-path for '打开微信', got ok=%v dec=%+v", ok2, fp2)
	}
	for _, cmd := range []string{"打开我的反重力", "打开我的谷歌反重力", "切到反重力"} {
		fpAGY, okAGY := tryFastPathDecision(cmd)
		if !okAGY || fpAGY.Action != "open_app" || fpAGY.App != "Antigravity" || !fpAGY.FinishAfter {
			t.Fatalf("expected instant open_app Antigravity for %q, got ok=%v dec=%+v", cmd, okAGY, fpAGY)
		}
	}
	if !isPureOpenAppIntent("打开我的未知应用") {
		t.Fatalf("expected pure open intent for '打开我的未知应用'")
	}
	if isPureOpenAppIntent("打开我的反重力帮我写个脚本") {
		t.Fatalf("command with secondary action must NOT be pure open intent")
	}
	if !isInstructionEcho("打开我的谷歌反重力", "打开我的谷歌反重力") {
		t.Fatalf("expected echo detection to catch repeated meta-instruction")
	}
	fp3, ok3 := tryFastPathDecision("往下滑")
	if !ok3 || fp3.Action != "scroll" || !fp3.FinishAfter {
		t.Fatalf("expected instant scroll fast-path for '往下滑', got ok=%v dec=%+v", ok3, fp3)
	}
	fp4, ok4 := tryFastPathDecision("查一下苹果最新股价")
	if !ok4 || fp4.Action != "open_url" {
		t.Fatalf("expected web search fast-path for '查一下苹果最新股价', got ok=%v dec=%+v", ok4, fp4)
	}
	if _, ok := tryFastPathDecision("查一下桌面文件"); ok {
		t.Fatalf("local file lookup should NOT be intercepted as web search")
	}
	if _, ok := tryFastPathDecision("打开我的谷歌浏览器查一下杭州明天的天气并截图发给微信"); ok {
		t.Fatalf("compound multi-step instruction should not be intercepted by fast-path")
	}

	// Verify Google Antigravity local agent routing vs GUI vision routing
	if p, ok := routeToAntigravity("让反重力帮我查一下今天的git提交记录"); !ok || p != "帮我查一下今天的git提交记录" {
		t.Fatalf("expected explicit Antigravity route, got ok=%v prompt=%q", ok, p)
	}
	if _, ok := routeToAntigravity("打开我的反重力"); ok {
		t.Fatalf("pure open-app '打开我的反重力' must NOT route to agy CLI; should use instant GUI open_app")
	}
	if _, ok := routeToAntigravity("帮我把桌面上的文件整理并统计一下"); !ok {
		t.Fatalf("local file task should auto-route to Antigravity")
	}
	if _, ok := routeToAntigravity("给微信里的张三发消息说我晚上七点到"); ok {
		t.Fatalf("WeChat GUI messaging task should stay on GUI vision engine")
	}
}

func TestAIOperatorLiveVisionDecision(t *testing.T) {
	eps := discoverVisionEndpoints()
	if len(eps) == 0 {
		t.Skip("no vision endpoints configured")
	}
	// Minimal valid 16x16 JPEG/PNG so live vision API test works even when screen capture is locked in headless CLI
	tmp := "/tmp/myremote_ai_test_snap.jpg"
	defer os.Remove(tmp)
	var data []byte
	if err := exec.Command("/usr/sbin/screencapture", "-x", "-t", "jpg", tmp).Run(); err == nil {
		_ = exec.Command("/usr/bin/sips", "-Z", "1280", tmp).Run()
		data, _ = os.ReadFile(tmp)
	}
	if len(data) == 0 {
		// Generate a real valid 64x64 JPEG via Go stdlib to verify end-to-end SiliconFlow Qwen3-VL JSON schema + parsing
		img := image.NewRGBA(image.Rect(0, 0, 64, 64))
		for y := 0; y < 64; y++ {
			for x := 0; x < 64; x++ {
				img.Set(x, y, color.RGBA{R: 30, G: 41, B: 59, A: 255})
			}
		}
		var buf bytes.Buffer
		_ = jpeg.Encode(&buf, img, &jpeg.Options{Quality: 80})
		data = buf.Bytes()
	}

	op := newAIOperator(nil)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	snap := aiSnapshotResp{
		ImageB64:    base64.StdEncoding.EncodeToString(data),
		FrontApp:    "Finder",
		RunningApps: []string{"Finder", "WeChat", "Google Chrome"},
	}
	dec, model, err := op.queryVisionDecision(ctx, eps, "打开备忘录", snap, nil, 1, 0, "", "")
	if err != nil {
		t.Fatalf("live vision decision failed: %v", err)
	}
	t.Logf("model=%s action=%s app=%q status=%q risk=%s thought=%q", model, dec.Action, dec.App, dec.Status, dec.Risk, dec.Thought)
	if dec.Action != "open_app" {
		t.Fatalf("expected open_app for '打开备忘录', got %q", dec.Action)
	}
}

func TestAIOperatorSteerQueue(t *testing.T) {
	op := newAIOperator(nil)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	op.mu.Lock()
	op.activeTaskID = "t1"
	op.activeEngine = "gui"
	op.cancelFn = cancel
	op.mu.Unlock()

	op.steer("别点那个，点右边第二个")
	steers := op.drainSteers()
	if len(steers) != 1 || steers[0] != "别点那个，点右边第二个" {
		t.Fatalf("unexpected steers: %+v", steers)
	}
	if again := op.drainSteers(); len(again) != 0 {
		t.Fatalf("expected empty steer queue after drain, got %+v", again)
	}
	_ = ctx
}

func TestFastPathProxyAndInstalledApps(t *testing.T) {
	// ASR typo "硅谷浏览器" -> Google Chrome
	decChrome, ok := tryFastPathDecision("打开我的硅谷浏览器")
	if !ok || decChrome.Action != "open_app" || decChrome.App != "Google Chrome" {
		t.Fatalf("expected Google Chrome for 硅谷浏览器, got ok=%v dec=%+v", ok, decChrome)
	}

	// "把我的微信打开" natural phrasing
	decWX, ok := tryFastPathDecision("把我的微信打开")
	if !ok || decWX.Action != "open_app" || decWX.App != "WeChat" {
		t.Fatalf("expected WeChat for 把我的微信打开, got ok=%v dec=%+v", ok, decWX)
	}

	// Close current window phrasing
	decClose, ok := tryFastPathDecision("你关闭我现在这个")
	if !ok || decClose.Action != "hotkey" {
		t.Fatalf("expected hotkey cmd+w for 你关闭我现在这个, got ok=%v dec=%+v", ok, decClose)
	}

	// Dynamic proxy/VPN app detection when installed on this Mac (e.g. Clash Verge)
	if installed := findInstalledAppByCandidates([]string{"Clash Verge", "ClashX Pro", "ClashX", "Surge", "V2rayU"}); installed != "" {
		for _, phrase := range []string{"打开我的翻墙软件", "把翻墙软件打开", "打开梯子", "打开代理软件"} {
			decProxy, ok := tryFastPathDecision(phrase)
			if !ok || decProxy.Action != "open_app" || decProxy.App != installed {
				t.Fatalf("phrase %q: expected %q, got ok=%v dec=%+v", phrase, installed, ok, decProxy)
			}
		}
	}
}
