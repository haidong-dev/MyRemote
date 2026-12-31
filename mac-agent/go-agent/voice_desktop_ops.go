package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// desktopVoiceOpResult represents an instant 0ms local desktop operation tailored specifically
// for things that are effortless on Mac-to-Mac (drag-drop files, copy/paste, select-all,
// screenshots, window split/maximize) yet painful on a phone touchscreen.
type desktopVoiceOpResult struct {
	Handled bool
	Action  string
	Status  string
	Summary string
	Detail  string
	Thought string
	Err     error
}

type localFileCandidate struct {
	Path    string
	Name    string
	Size    int64
	ModTime time.Time
	Source  string
}

func formatFileSizeCN(bytes int64) string {
	switch {
	case bytes >= 1024*1024:
		return fmt.Sprintf("%.1f MB", float64(bytes)/(1024.0*1024.0))
	case bytes >= 1024:
		return fmt.Sprintf("%.1f KB", float64(bytes)/1024.0)
	default:
		return fmt.Sprintf("%d B", bytes)
	}
}

func inferFolderFilter(s string) string {
	switch {
	case strings.Contains(s, "下载"):
		return "downloads"
	case strings.Contains(s, "文档"):
		return "documents"
	case strings.Contains(s, "桌面"):
		return "desktop"
	default:
		return "all"
	}
}

func inferExtFilter(s string) []string {
	lower := strings.ToLower(s)
	switch {
	case strings.Contains(lower, "pdf"):
		return []string{".pdf"}
	case strings.Contains(lower, "excel") || strings.Contains(lower, "xlsx") || strings.Contains(s, "表格"):
		return []string{".xlsx", ".xls", ".csv", ".numbers"}
	case strings.Contains(lower, "ppt") || strings.Contains(s, "演示") || strings.Contains(s, "幻灯片"):
		return []string{".pptx", ".ppt", ".key"}
	case strings.Contains(lower, "word") || strings.Contains(lower, "docx") || strings.Contains(s, "合同"):
		return []string{".docx", ".doc", ".pdf", ".pages"}
	case strings.Contains(s, "截图") || strings.Contains(s, "截屏") || strings.Contains(s, "图片") || strings.Contains(s, "照片") || strings.Contains(s, "图"):
		return []string{".png", ".jpg", ".jpeg", ".webp", ".heic", ".gif"}
	case strings.Contains(s, "视频") || strings.Contains(lower, "mp4") || strings.Contains(lower, "mov"):
		return []string{".mp4", ".mov", ".mkv", ".webm"}
	case strings.Contains(s, "压缩包") || strings.Contains(lower, "zip"):
		return []string{".zip", ".tar", ".gz", ".rar", ".7z"}
	default:
		return nil
	}
}

func inferFileKeyword(s string) string {
	// Extract quoted or explicit keyword like "报价单" / "周报" / "发票"
	for _, pair := range [][2]string{{"「", "」"}, {"《", "》"}, {"“", "”"}, {"\"", "\""}} {
		if i := strings.Index(s, pair[0]); i >= 0 {
			rest := s[i+len(pair[0]):]
			if j := strings.Index(rest, pair[1]); j > 0 {
				return strings.TrimSpace(rest[:j])
			}
		}
	}
	// Strip common boilerplate words to check if a specific filename keyword remains (e.g. "把桌面报价单传到手机")
	cleaned := s
	for _, stop := range []string{
		"帮我把", "请把", "帮我", "给我", "把",
		"电脑上的", "电脑里的", "电脑", "桌面上的", "桌面的", "桌面里", "桌面",
		"下载里的", "下载目录里", "下载目录", "下载的", "下载", "文档里的", "文档里", "文档",
		"最新的", "最新", "刚刚", "刚才", "那个", "这个", "一份", "一张", "一个",
		"传到我手机", "发到我手机", "传到手机", "发到手机", "同步到手机", "发给我手机", "发我手机", "传给我", "发给我",
		"粘到微信", "粘贴到微信", "发到微信", "拖到微信", "放到微信", "发微信",
		"粘到钉钉", "发到钉钉", "拖到钉钉", "粘到飞书", "发到飞书", "粘到邮件", "发到邮件",
		"粘到当前窗口", "粘到当前聊天", "粘贴到当前", "移到桌面", "移动到桌面", "拷贝到桌面", "复制到桌面",
		"文件", "图片", "照片", "截图", "截屏", "pdf", "PDF", "excel", "Excel", "ppt", "PPT", "word", "Word", "表格", "压缩包",
	} {
		cleaned = strings.ReplaceAll(cleaned, stop, "")
	}
	cleaned = strings.Trim(strings.TrimSpace(cleaned), "。？！?!，,的里上 ")
	if len([]rune(cleaned)) >= 2 && len([]rune(cleaned)) <= 16 {
		return cleaned
	}
	return ""
}

func scanRecentMacFiles(folderFilter string, exts []string, keyword string, limit int) []localFileCandidate {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return nil
	}
	type dirSpec struct {
		path   string
		source string
	}
	var dirs []dirSpec
	switch folderFilter {
	case "desktop":
		dirs = []dirSpec{{filepath.Join(home, "Desktop"), "桌面"}}
	case "downloads":
		dirs = []dirSpec{{filepath.Join(home, "Downloads"), "下载"}}
	case "documents":
		dirs = []dirSpec{{filepath.Join(home, "Documents"), "文档"}}
	default:
		dirs = []dirSpec{
			{filepath.Join(home, "Desktop"), "桌面"},
			{filepath.Join(home, "Downloads"), "下载"},
			{filepath.Join(home, "Documents"), "文档"},
		}
	}

	extSet := make(map[string]bool)
	for _, e := range exts {
		extSet[strings.ToLower(e)] = true
	}
	kwLower := strings.ToLower(strings.TrimSpace(keyword))

	var all []localFileCandidate
	for _, d := range dirs {
		entries, err := os.ReadDir(d.path)
		if err != nil {
			continue
		}
		for _, ent := range entries {
			name := ent.Name()
			if strings.HasPrefix(name, ".") || ent.IsDir() {
				continue
			}
			info, err := ent.Info()
			if err != nil || info.Size() == 0 {
				continue
			}
			ext := strings.ToLower(filepath.Ext(name))
			if len(extSet) > 0 && !extSet[ext] {
				continue
			}
			if kwLower != "" && !strings.Contains(strings.ToLower(name), kwLower) {
				continue
			}
			all = append(all, localFileCandidate{
				Path:    filepath.Join(d.path, name),
				Name:    name,
				Size:    info.Size(),
				ModTime: info.ModTime(),
				Source:  d.source,
			})
		}
	}

	sort.Slice(all, func(i, j int) bool {
		return all[i].ModTime.After(all[j].ModTime)
	})
	if limit > 0 && len(all) > limit {
		all = all[:limit]
	}
	return all
}

func extractTargetDropApp(s string) string {
	targets := []struct {
		kw  string
		app string
	}{
		{"微信", "WeChat"},
		{"钉钉", "DingTalk"},
		{"飞书", "Lark"},
		{"企业微信", "企业微信"},
		{"邮件", "Mail"},
		{"谷歌浏览器", "Google Chrome"},
		{"浏览器", "Google Chrome"},
		{"chrome", "Google Chrome"},
		{"safari", "Safari"},
		{"备忘录", "Notes"},
		{"访达", "Finder"},
		{"反重力", "Antigravity"},
	}
	lower := strings.ToLower(s)
	for _, t := range targets {
		if strings.Contains(s, t.kw) || strings.Contains(lower, t.kw) {
			return t.app
		}
	}
	return ""
}

func parseSplitApps(s string) (string, string) {
	// Parse patterns like "把微信和浏览器左右分屏" / "让备忘录与Chrome分屏"
	cleaned := s
	for _, p := range []string{"帮我把", "请把", "帮我让", "把", "让", "将"} {
		cleaned = strings.TrimPrefix(cleaned, p)
	}
	for _, suf := range []string{"左右分屏", "分屏显示", "分屏排列", "并排显示", "分屏"} {
		if idx := strings.Index(cleaned, suf); idx >= 0 {
			cleaned = cleaned[:idx]
		}
	}
	cleaned = strings.TrimSpace(cleaned)
	var parts []string
	for _, sep := range []string{"和", "与", "跟", "、", ","} {
		if strings.Contains(cleaned, sep) {
			parts = strings.SplitN(cleaned, sep, 2)
			break
		}
	}
	if len(parts) != 2 {
		return "", ""
	}
	left := resolveMacAppName(strings.TrimSpace(parts[0]))
	right := resolveMacAppName(strings.TrimSpace(parts[1]))
	return left, right
}

func copyFileLocal(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.Create(dst)
	if err != nil {
		return err
	}
	defer out.Close()
	if _, err := io.Copy(out, in); err != nil {
		return err
	}
	return out.Sync()
}

// tryDesktopVoiceOp executes high-frequency "easy on computer, hard on phone touchscreen"
// workflows natively on Mac in <0.3s with ZERO LLM latency and ZERO API key requirement.
func (op *aiOperator) tryDesktopVoiceOp(instruction, phoneClipboard string) desktopVoiceOpResult {
	s := strings.TrimSpace(strings.Trim(instruction, "。？！?!，, "))
	if s == "" {
		return desktopVoiceOpResult{}
	}

	// 1. Screenshot Mac directly to iPhone Photos/Share ("把电脑当前画面截个图发我手机" / "截屏发我")
	if (strings.Contains(s, "截图") || strings.Contains(s, "截屏") || strings.Contains(s, "截个图")) &&
		(strings.Contains(s, "手机") || strings.Contains(s, "发我") || strings.Contains(s, "给我") || strings.Contains(s, "传")) &&
		!strings.Contains(s, "桌面") && !strings.Contains(s, "下载") && !strings.Contains(s, "最新") {
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_screenshot_to_phone"}`))
		}
		return desktopVoiceOpResult{
			Handled: true,
			Action:  "screenshot_to_phone",
			Status:  "正在截取 Mac 高清屏幕并传到你手机…",
			Summary: "已截取 Mac 画面并传到你的手机",
			Thought: "手机触屏难以直接取电脑高清截屏，已直接调用 Mac 原生截屏并通过高速通道回传手机。",
		}
	}

	// 2. Paste Phone Clipboard into Mac ("把手机剪贴板粘贴到电脑" / "粘贴手机复制的内容")
	if (strings.Contains(s, "手机") && (strings.Contains(s, "粘贴") || strings.Contains(s, "粘到") || strings.Contains(s, "粘进") || strings.Contains(s, "贴到"))) ||
		s == "粘贴手机剪贴板" || s == "粘贴剪贴板" || s == "粘贴" {
		clip := strings.TrimSpace(phoneClipboard)
		if clip != "" {
			if op.sess != nil {
				b, _ := json.Marshal(map[string]any{
					"type":  "ai_type",
					"text":  clip,
					"enter": strings.Contains(s, "回车") || strings.Contains(s, "发送"),
					"label": "粘贴手机剪贴板",
				})
				op.sess.sendHelper(b)
			}
			preview := clip
			if rs := []rune(preview); len(rs) > 26 {
				preview = string(rs[:26]) + "…"
			}
			return desktopVoiceOpResult{
				Handled: true,
				Action:  "paste_from_phone",
				Status:  "正在将手机剪贴板粘贴到电脑…",
				Summary: "已将手机剪贴板粘贴到电脑",
				Detail:  "已粘贴内容：\n" + clip,
				Thought: "检测到用户要求粘贴手机剪贴板，已直接将手机剪贴板文本安全注入 Mac 当前焦点输入框（" + preview + "）。",
			}
		}
		// If phone clipboard wasn't attached, send native Mac Cmd+V
		if op.sess != nil {
			b, _ := json.Marshal(map[string]any{"type": "ai_hotkey", "keys": []string{"cmd", "v"}})
			op.sess.sendHelper(b)
		}
		return desktopVoiceOpResult{
			Handled: true,
			Action:  "hotkey",
			Status:  "在电脑执行粘贴 (⌘V)",
			Summary: "已在电脑执行粘贴 (⌘V)",
			Thought: "手机剪贴板为空，已直接向 Mac 发送 ⌘V 粘贴电脑剪贴板内容。",
		}
	}

	// 3. Copy Browser URL to iPhone ("复制当前浏览器网址" / "把当前网址发我")
	if (strings.Contains(s, "网址") || strings.Contains(s, "链接") || strings.Contains(strings.ToLower(s), "url")) &&
		(strings.Contains(s, "复制") || strings.Contains(s, "发我") || strings.Contains(s, "给我") || strings.Contains(s, "手机")) {
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_copy_to_phone","copy_url":true}`))
		}
		return desktopVoiceOpResult{
			Handled: true,
			Action:  "copy_url_to_phone",
			Status:  "正在复制当前浏览器网址并同步到手机…",
			Summary: "已复制当前网址到你的手机剪贴板",
			Thought: "手机远程难以精准点中浏览器地址栏复制，已自动执行 ⌘L + ⌘C 并将网址同步到手机剪贴板。",
		}
	}

	// 4. Select All & Copy to iPhone ("全选复制当前内容到手机" / "把当前选中内容复制到手机")
	if strings.Contains(s, "复制") && (strings.Contains(s, "手机") || strings.Contains(s, "给我") || strings.Contains(s, "全选")) &&
		!strings.Contains(s, "文件") && !strings.Contains(s, "桌面") && !strings.Contains(s, "下载") {
		selectAll := strings.Contains(s, "全选") || strings.Contains(s, "全部") || strings.Contains(s, "整个") || strings.Contains(s, "页面") || strings.Contains(s, "当前内容")
		if op.sess != nil {
			b, _ := json.Marshal(map[string]any{
				"type":       "ai_copy_to_phone",
				"select_all": selectAll,
				"copy_url":   false,
			})
			op.sess.sendHelper(b)
		}
		desc := "已复制选中内容到你的手机剪贴板"
		if selectAll {
			desc = "已全选并复制当前内容到你的手机剪贴板"
		}
		return desktopVoiceOpResult{
			Handled: true,
			Action:  "copy_to_phone",
			Status:  desc,
			Summary: desc,
			Thought: "手机划选文字和按 ⌘A/⌘C 极其不便，已直接替你在 Mac 完成复制并自动写入手机系统剪贴板。",
		}
	}

	// 5. File-to-Phone Transfer ("把桌面最新文件/PDF/截图/报价单传到我手机")
	if (strings.Contains(s, "传到") || strings.Contains(s, "发到") || strings.Contains(s, "同步到") || strings.Contains(s, "发我") || strings.Contains(s, "给我")) &&
		strings.Contains(s, "手机") &&
		(strings.Contains(s, "文件") || strings.Contains(s, "桌面") || strings.Contains(s, "下载") || strings.Contains(s, "文档") ||
			strings.Contains(strings.ToLower(s), "pdf") || strings.Contains(s, "表格") || strings.Contains(s, "图片") || strings.Contains(s, "截图") || strings.Contains(s, "最新")) {
		folder := inferFolderFilter(s)
		exts := inferExtFilter(s)
		kw := inferFileKeyword(s)
		matches := scanRecentMacFiles(folder, exts, kw, 3)
		if len(matches) == 0 && kw != "" {
			// Fallback without strict keyword if user phrased naturally
			matches = scanRecentMacFiles(folder, exts, "", 3)
		}
		if len(matches) == 0 {
			return desktopVoiceOpResult{
				Handled: true,
				Action:  "send_file_to_phone",
				Status:  "未找到匹配的本地文件",
				Summary: "未在桌面/下载/文档中找到匹配文件",
				Thought: "已扫描指定目录，但没有找到符合条件的文件。",
				Err:     fmt.Errorf("未找到匹配的本地文件"),
			}
		}
		picked := matches[0]
		if op.sess != nil {
			b, _ := json.Marshal(map[string]any{
				"type": "ai_send_file_to_phone",
				"path": picked.Path,
			})
			op.sess.sendHelper(b)
		}
		return desktopVoiceOpResult{
			Handled: true,
			Action:  "send_file_to_phone",
			Status:  fmt.Sprintf("正在传送「%s」到你手机…", picked.Name),
			Summary: fmt.Sprintf("已传送 %s (%s) 到手机", picked.Name, formatFileSizeCN(picked.Size)),
			Detail:  fmt.Sprintf("来源：%s\n文件：%s\n大小：%s\n修改时间：%s\n\n已通过加密通道直传至手机，可直接保存或转发微信。", picked.Source, picked.Name, formatFileSizeCN(picked.Size), picked.ModTime.Format("01-02 15:04")),
			Thought: fmt.Sprintf("在%s精准定位到最新匹配文件 %s，已直接通过高速通道推送到手机，免去手机端找文件和拖拽操作。", picked.Source, picked.Name),
		}
	}

	// 6. Drag-Drop Replacement: Paste Local Mac File Directly into Target App ("把桌面最新图片粘到微信" / "把下载最新PDF拖到邮件")
	if (strings.Contains(s, "粘到") || strings.Contains(s, "粘贴到") || strings.Contains(s, "拖到") || strings.Contains(s, "放到") || strings.Contains(s, "发到")) &&
		!strings.Contains(s, "手机") &&
		(strings.Contains(s, "文件") || strings.Contains(s, "图片") || strings.Contains(s, "截图") || strings.Contains(s, "照片") ||
			strings.Contains(strings.ToLower(s), "pdf") || strings.Contains(s, "表格") || strings.Contains(s, "最新") || strings.Contains(s, "桌面") || strings.Contains(s, "下载")) {
		folder := inferFolderFilter(s)
		exts := inferExtFilter(s)
		kw := inferFileKeyword(s)
		targetApp := extractTargetDropApp(s)
		matches := scanRecentMacFiles(folder, exts, kw, 3)
		if len(matches) == 0 && kw != "" {
			matches = scanRecentMacFiles(folder, exts, "", 3)
		}
		if len(matches) == 0 {
			return desktopVoiceOpResult{
				Handled: true,
				Action:  "paste_file_to_app",
				Status:  "未找到匹配的本地文件",
				Summary: "未在桌面/下载/文档中找到匹配文件",
				Err:     fmt.Errorf("未找到匹配的本地文件"),
			}
		}
		picked := matches[0]
		if op.sess != nil {
			b, _ := json.Marshal(map[string]any{
				"type": "ai_paste_file_to_app",
				"path": picked.Path,
				"app":  targetApp,
			})
			op.sess.sendHelper(b)
		}
		appLabel := targetApp
		if appLabel == "" {
			appLabel = "当前窗口"
		}
		return desktopVoiceOpResult{
			Handled: true,
			Action:  "paste_file_to_app",
			Status:  fmt.Sprintf("正在将「%s」粘贴到 %s…", picked.Name, appLabel),
			Summary: fmt.Sprintf("已把 %s 放入 %s（未自动发送，可确认）", picked.Name, appLabel),
			Detail:  fmt.Sprintf("文件：%s（%s · %s）\n目标应用：%s\n\n已用 macOS 文件对象剪贴板直接粘贴，等效于电脑拖拽文件；为保证安全未自动按发送。", picked.Name, picked.Source, formatFileSizeCN(picked.Size), appLabel),
			Thought: fmt.Sprintf("手机上跨窗口拖拽文件非常困难，已将 %s 作为真实文件对象写入系统剪贴板并切到 %s 自动粘贴。", picked.Name, appLabel),
		}
	}

	// 7. Quick Move / Copy Latest File Between Downloads & Desktop ("把下载里最新的文件移到桌面")
	if (strings.Contains(s, "移到桌面") || strings.Contains(s, "移动到桌面") || strings.Contains(s, "拷贝到桌面") || strings.Contains(s, "复制到桌面")) &&
		strings.Contains(s, "下载") {
		home, _ := os.UserHomeDir()
		exts := inferExtFilter(s)
		kw := inferFileKeyword(s)
		matches := scanRecentMacFiles("downloads", exts, kw, 1)
		if len(matches) == 0 && kw != "" {
			matches = scanRecentMacFiles("downloads", exts, "", 1)
		}
		if len(matches) == 0 {
			return desktopVoiceOpResult{Handled: true, Action: "move_file", Status: "下载目录未找到匹配文件", Summary: "下载目录里没有找到对应文件", Err: fmt.Errorf("未找到匹配文件")}
		}
		picked := matches[0]
		dst := filepath.Join(home, "Desktop", picked.Name)
		isCopy := strings.Contains(s, "拷贝") || strings.Contains(s, "复制")
		var opErr error
		if isCopy {
			opErr = copyFileLocal(picked.Path, dst)
		} else {
			opErr = os.Rename(picked.Path, dst)
		}
		verb := "移动"
		if isCopy {
			verb = "复制"
		}
		if opErr != nil {
			return desktopVoiceOpResult{Handled: true, Action: "move_file", Status: verb + "失败", Summary: fmt.Sprintf("%s失败：%v", verb, opErr), Err: opErr}
		}
		return desktopVoiceOpResult{
			Handled: true,
			Action:  "move_file",
			Status:  fmt.Sprintf("已把「%s」%s到桌面", picked.Name, verb),
			Summary: fmt.Sprintf("已将 %s %s到桌面", picked.Name, verb),
			Thought: fmt.Sprintf("直接在 Mac 文件系统完成%s，替代手机端打开两个访达窗口拖拽。", verb),
		}
	}

	// 8. List Recent Files on Desktop / Downloads ("看看桌面最新有哪些文件" / "下载里最新的文件")
	if (strings.Contains(s, "哪些文件") || strings.Contains(s, "什么文件") || strings.Contains(s, "最新文件列表") || strings.Contains(s, "看看桌面") || strings.Contains(s, "看看下载")) &&
		!strings.Contains(s, "传") && !strings.Contains(s, "发") && !strings.Contains(s, "粘") {
		folder := inferFolderFilter(s)
		files := scanRecentMacFiles(folder, inferExtFilter(s), "", 6)
		if len(files) == 0 {
			return desktopVoiceOpResult{Handled: true, Action: "list_files", Status: "目录为空", Summary: "未找到最近文件"}
		}
		var sb strings.Builder
		for i, f := range files {
			sb.WriteString(fmt.Sprintf("%d. [%s] %s（%s · %s）\n", i+1, f.Source, f.Name, formatFileSizeCN(f.Size), f.ModTime.Format("01-02 15:04")))
		}
		return desktopVoiceOpResult{
			Handled: true,
			Action:  "list_files",
			Status:  fmt.Sprintf("找到最近 %d 个文件", len(files)),
			Summary: fmt.Sprintf("最新文件：%s（共列出 %d 个）", files[0].Name, len(files)),
			Detail:  sb.String() + "\n你可以直接说「把桌面最新的 XX 传到我手机」或「粘到微信」。",
			Thought: "直接读取本机文件列表并返回，免去手机端打开访达翻找目录。",
		}
	}

	// 9. Window Split / Maximize / Snap ("把微信和浏览器左右分屏" / "窗口最大化" / "窗口放左边")
	if strings.Contains(s, "分屏") || strings.Contains(s, "并排") {
		left, right := parseSplitApps(s)
		if left != "" && right != "" {
			if op.sess != nil {
				b, _ := json.Marshal(map[string]any{
					"type":      "ai_window_arrange",
					"layout":    "split",
					"app_left":  left,
					"app_right": right,
				})
				op.sess.sendHelper(b)
			}
			return desktopVoiceOpResult{
				Handled: true,
				Action:  "window_arrange",
				Status:  fmt.Sprintf("正在将 %s 与 %s 左右分屏…", left, right),
				Summary: fmt.Sprintf("已将 %s（左）与 %s（右）左右分屏", left, right),
				Thought: "手机触屏难以拖动调整两个 Mac 窗口边缘，已直接调用系统窗口 API 精准左右 50% 排列。",
			}
		}
	}
	switch s {
	case "窗口最大化", "最大化", "铺满屏幕", "把窗口放大":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_window_arrange","layout":"maximize"}`))
		}
		return desktopVoiceOpResult{Handled: true, Action: "window_arrange", Status: "正在最大化当前窗口…", Summary: "已最大化当前窗口", Thought: "已通过 macOS 窗口 API 将当前窗口一键铺满工作区。"}
	case "窗口放左边", "放左边", "靠左半屏", "左半屏":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_window_arrange","layout":"left"}`))
		}
		return desktopVoiceOpResult{Handled: true, Action: "window_arrange", Status: "正在将窗口靠左半屏…", Summary: "已将当前窗口贴靠左半屏", Thought: "已通过窗口 API 贴靠左半屏。"}
	case "窗口放右边", "放右边", "靠右半屏", "右半屏":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_window_arrange","layout":"right"}`))
		}
		return desktopVoiceOpResult{Handled: true, Action: "window_arrange", Status: "正在将窗口靠右半屏…", Summary: "已将当前窗口贴靠右半屏", Thought: "已通过窗口 API 贴靠右半屏。"}
	case "窗口居中", "居中显示":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_window_arrange","layout":"center"}`))
		}
		return desktopVoiceOpResult{Handled: true, Action: "window_arrange", Status: "正在将窗口居中…", Summary: "已将当前窗口居中", Thought: "已通过窗口 API 居中排列。"}
	case "看桌面", "显示桌面", "切到桌面", "切换到桌面", "回到桌面", "切回桌面", "回到电脑桌面", "查看桌面", "切回窗口", "恢复窗口", "回到窗口", "隐藏桌面":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"quick_action","action":"desktop"}`))
		}
		if strings.Contains(s, "窗口") || strings.Contains(s, "隐藏") {
			return desktopVoiceOpResult{Handled: true, Action: "show_desktop", Status: "正在恢复所有窗口…", Summary: "已切回应用窗口", Thought: "已调用 macOS 原生 Show Desktop 切换回窗口。"}
		}
		return desktopVoiceOpResult{Handled: true, Action: "show_desktop", Status: "正在切换到 Mac 桌面…", Summary: "已切换到 Mac 桌面（再说「切回窗口」或点顶栏按键即可恢复）", Thought: "已调用 macOS 原生 Show Desktop 移开所有窗口，方便直接查看桌面文件。"}
	}

	// 10. Hard-on-Phone Desktop Hotkeys (Save / Clear / Find / Tabs / Switch App / Dismiss Dialog)
	switch s {
	case "保存", "保存文档", "保存当前文档", "保存文件":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_hotkey","keys":["cmd","s"]}`))
		}
		return desktopVoiceOpResult{Handled: true, Action: "hotkey", Status: "保存当前文档 (⌘S)", Summary: "已保存当前文档 (⌘S)", Thought: "手机端难以单手按 ⌘S，已直接发送保存快捷键。"}
	case "全选删除", "全选并删除", "清空输入框", "清空内容":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_hotkey","keys":["cmd","a"]}`))
			time.Sleep(90 * time.Millisecond)
			op.sess.sendHelper([]byte(`{"type":"ai_hotkey","keys":["backspace"]}`))
		}
		return desktopVoiceOpResult{Handled: true, Action: "hotkey", Status: "全选并清空输入框", Summary: "已全选并清空当前输入框", Thought: "手机端连按退格太慢，已直接执行 ⌘A + Backspace。"}
	case "新建标签页", "新开标签页", "开个新标签":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_hotkey","keys":["cmd","t"]}`))
		}
		return desktopVoiceOpResult{Handled: true, Action: "hotkey", Status: "新建标签页 (⌘T)", Summary: "已新建标签页", Thought: "已发送 ⌘T 新建标签页。"}
	case "下一个标签页", "切换下一个标签", "右边标签页":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_hotkey","keys":["ctrl","tab"]}`))
		}
		return desktopVoiceOpResult{Handled: true, Action: "hotkey", Status: "切换到下一个标签页", Summary: "已切换到下一个标签页", Thought: "已发送 ⌃Tab 切换标签页。"}
	case "上一个标签页", "切换上一个标签", "左边标签页":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_hotkey","keys":["ctrl","shift","tab"]}`))
		}
		return desktopVoiceOpResult{Handled: true, Action: "hotkey", Status: "切换到上一个标签页", Summary: "已切换到上一个标签页", Thought: "已发送 ⌃⇧Tab 切换标签页。"}
	case "切到上一个窗口", "切回上一个软件", "切换上一个应用":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_hotkey","keys":["cmd","tab"]}`))
		}
		return desktopVoiceOpResult{Handled: true, Action: "hotkey", Status: "切回上一个应用 (⌘Tab)", Summary: "已切回上一个应用", Thought: "已发送 ⌘Tab 切换应用。"}
	case "关掉弹窗", "关闭弹窗", "取消弹窗":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_hotkey","keys":["esc"]}`))
		}
		return desktopVoiceOpResult{Handled: true, Action: "hotkey", Status: "关闭当前弹窗 (Esc)", Summary: "已按 Esc 关闭弹窗", Thought: "已发送 Esc 键关闭弹窗。"}
	case "放大", "放大页面", "字体放大":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_hotkey","keys":["cmd","="]}`))
		}
		return desktopVoiceOpResult{Handled: true, Action: "hotkey", Status: "放大显示 (⌘+)", Summary: "已放大当前页面显示", Thought: "已发送 ⌘+ 放大显示。"}
	case "缩小", "缩小页面", "字体缩小":
		if op.sess != nil {
			op.sess.sendHelper([]byte(`{"type":"ai_hotkey","keys":["cmd","-"]}`))
		}
		return desktopVoiceOpResult{Handled: true, Action: "hotkey", Status: "缩小显示 (⌘-)", Summary: "已缩小当前页面显示", Thought: "已发送 ⌘- 缩小显示。"}
	}

	// 11. In-Page Find ("在页面里查找 报价" / "页面搜索 合同")
	for _, pref := range []string{"在页面里查找", "在页面里搜索", "页面查找", "页面搜索", "页内查找", "页内搜索"} {
		if strings.HasPrefix(s, pref) {
			kw := strings.TrimSpace(strings.TrimPrefix(s, pref))
			if kw != "" {
				if op.sess != nil {
					op.sess.sendHelper([]byte(`{"type":"ai_hotkey","keys":["cmd","f"]}`))
					time.Sleep(140 * time.Millisecond)
					b, _ := json.Marshal(map[string]any{"type": "ai_type", "text": kw, "enter": true, "label": "页内查找：" + kw})
					op.sess.sendHelper(b)
				}
				return desktopVoiceOpResult{
					Handled: true,
					Action:  "find_in_page",
					Status:  "页内查找：" + kw,
					Summary: "已在当前页面高亮查找「" + kw + "」",
					Thought: "已发送 ⌘F 并自动输入关键词查找，省去手机端按组合键再打字。",
				}
			}
		}
	}

	return desktopVoiceOpResult{}
}
