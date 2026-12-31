package main

import (
	"testing"
)

func TestDesktopVoiceOpsParsingAndDispatch(t *testing.T) {
	op := newAIOperator(nil)

	// 1. Copy browser URL
	res := op.tryDesktopVoiceOp("复制当前浏览器网址给我", "")
	if !res.Handled || res.Action != "copy_url_to_phone" {
		t.Fatalf("expected copy_url_to_phone, got %+v", res)
	}

	// 2. Select all & copy to phone
	res = op.tryDesktopVoiceOp("全选复制当前内容到手机", "")
	if !res.Handled || res.Action != "copy_to_phone" {
		t.Fatalf("expected copy_to_phone, got %+v", res)
	}

	// 3. Paste phone clipboard
	res = op.tryDesktopVoiceOp("把手机剪贴板粘贴到电脑", "测试粘贴文本 123")
	if !res.Handled || res.Action != "paste_from_phone" {
		t.Fatalf("expected paste_from_phone, got %+v", res)
	}

	// 4. Screenshot to phone
	res = op.tryDesktopVoiceOp("把电脑当前画面截个图发我手机", "")
	if !res.Handled || res.Action != "screenshot_to_phone" {
		t.Fatalf("expected screenshot_to_phone, got %+v", res)
	}

	// 5. Split two apps side-by-side
	res = op.tryDesktopVoiceOp("把微信和谷歌浏览器左右分屏", "")
	if !res.Handled || res.Action != "window_arrange" {
		t.Fatalf("expected window_arrange split, got %+v", res)
	}

	// 6. Save doc
	res = op.tryDesktopVoiceOp("保存当前文档", "")
	if !res.Handled || res.Action != "hotkey" {
		t.Fatalf("expected save hotkey, got %+v", res)
	}

	// 7. In-page find
	res = op.tryDesktopVoiceOp("在页面里查找 报价单", "")
	if !res.Handled || res.Action != "find_in_page" {
		t.Fatalf("expected find_in_page, got %+v", res)
	}

	// 8. Parse split apps helper
	l, r := parseSplitApps("把微信和浏览器左右分屏")
	if l != "WeChat" || r != "Google Chrome" {
		t.Fatalf("expected WeChat + Google Chrome, got %q + %q", l, r)
	}

	// 9. File keyword extraction
	if kw := inferFileKeyword("把桌面上的报价单传到我手机"); kw != "报价单" {
		t.Fatalf("expected keyword 报价单, got %q", kw)
	}

	// 10. Show Desktop / Restore Windows toggle
	if res := op.tryDesktopVoiceOp("切到桌面", ""); !res.Handled || res.Action != "show_desktop" {
		t.Fatalf("expected show_desktop, got %+v", res)
	}
	if res := op.tryDesktopVoiceOp("切回窗口", ""); !res.Handled || res.Action != "show_desktop" {
		t.Fatalf("expected show_desktop restore, got %+v", res)
	}
}
