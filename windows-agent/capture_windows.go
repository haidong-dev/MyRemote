//go:build windows

package main

import (
	"bytes"
	"context"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
)

const createNoWindowFlag = 0x08000000

type encoderInfo struct {
	FFmpegPath   string `json:"ffmpeg_path"`
	Encoder      string `json:"encoder"`
	CaptureInput string `json:"capture_input"`
	Ready        bool   `json:"ready"`
	Message      string `json:"message"`
}

var (
	encDetectOnce sync.Once
	cachedEncInfo encoderInfo
)

func locateFFmpegBinary() string {
	// 1. Check sibling directory next to MyRemoteHost.exe
	if exe, err := os.Executable(); err == nil {
		dir := filepath.Dir(exe)
		for _, rel := range []string{"ffmpeg.exe", filepath.Join("bin", "ffmpeg.exe")} {
			cand := filepath.Join(dir, rel)
			if st, err := os.Stat(cand); err == nil && !st.IsDir() {
				return cand
			}
		}
	}
	// 2. Check %LOCALAPPDATA%\MyRemote\ffmpeg.exe
	if localApp := strings.TrimSpace(os.Getenv("LOCALAPPDATA")); localApp != "" {
		cand := filepath.Join(localApp, "MyRemote", "ffmpeg.exe")
		if st, err := os.Stat(cand); err == nil && !st.IsDir() {
			return cand
		}
	}
	// 3. Check system PATH
	if p, err := exec.LookPath("ffmpeg.exe"); err == nil {
		return p
	}
	if p, err := exec.LookPath("ffmpeg"); err == nil {
		return p
	}
	return ""
}

func runHiddenCommandOutput(bin string, args ...string) string {
	cmd := exec.Command(bin, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: createNoWindowFlag}
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	_ = cmd.Run()
	return out.String()
}

func detectWindowsEncoder(preferred string) encoderInfo {
	encDetectOnce.Do(func() {
		ffmpeg := locateFFmpegBinary()
		if ffmpeg == "" {
			cachedEncInfo = encoderInfo{
				Ready:   false,
				Message: "未找到 ffmpeg.exe：请将 ffmpeg.exe 放在 MyRemoteHost.exe 同目录，或安装 ffmpeg 到系统 PATH",
			}
			return
		}

		encList := runHiddenCommandOutput(ffmpeg, "-hide_banner", "-encoders")
		fltList := runHiddenCommandOutput(ffmpeg, "-hide_banner", "-filters")

		hasEnc := func(name string) bool {
			return strings.Contains(encList, " "+name+" ")
		}

		chosen := "libx264"
		switch strings.ToLower(strings.TrimSpace(preferred)) {
		case "nvenc", "h264_nvenc":
			if hasEnc("h264_nvenc") {
				chosen = "h264_nvenc"
			}
		case "qsv", "h264_qsv":
			if hasEnc("h264_qsv") {
				chosen = "h264_qsv"
			}
		case "amf", "h264_amf":
			if hasEnc("h264_amf") {
				chosen = "h264_amf"
			}
		case "x264", "libx264":
			chosen = "libx264"
		default:
			// Auto-probe: verify hardware encoder actually initializes on this GPU, else cleanly fall back to libx264
			for _, cand := range []string{"h264_nvenc", "h264_qsv", "h264_amf"} {
				if !hasEnc(cand) {
					continue
				}
				probe := exec.Command(ffmpeg, "-hide_banner", "-loglevel", "error",
					"-f", "lavfi", "-i", "color=c=black:s=256x256:d=0.05",
					"-c:v", cand, "-f", "null", "-")
				probe.SysProcAttr = &syscall.SysProcAttr{CreationFlags: createNoWindowFlag}
				if probe.Run() == nil {
					chosen = cand
					break
				}
			}
		}

		captureInput := "gdigrab"
		if strings.Contains(fltList, "ddagrab") {
			// Verify ddagrab works on the primary desktop (Windows 10/11 DXGI Desktop Duplication)
			probe := exec.Command(ffmpeg, "-hide_banner", "-loglevel", "error",
				"-filter_complex", "ddagrab=output_idx=0:framerate=30,hwdownload,format=bgra",
				"-frames:v", "1", "-f", "null", "-")
			probe.SysProcAttr = &syscall.SysProcAttr{CreationFlags: createNoWindowFlag}
			if probe.Run() == nil {
				captureInput = "ddagrab"
			}
		}

		cachedEncInfo = encoderInfo{
			FFmpegPath:   ffmpeg,
			Encoder:      chosen,
			CaptureInput: captureInput,
			Ready:        true,
			Message:      fmt.Sprintf("%s + %s", captureInput, chosen),
		}
		log.Printf("[capture] detected Windows pipeline: ffmpeg=%s capture=%s encoder=%s", ffmpeg, captureInput, chosen)
	})
	return cachedEncInfo
}

func buildFFmpegCaptureArgs(info encoderInfo, mon DisplayInfo, fps, bitrateKbps, maxWidth int) []string {
	if fps < 15 {
		fps = 15
	} else if fps > 60 {
		fps = 60
	}
	if bitrateKbps < 800 {
		bitrateKbps = 800
	} else if bitrateKbps > 20000 {
		bitrateKbps = 20000
	}
	gop := fps * 2

	// Cap output width evenly (multiple of 2) while preserving exact aspect ratio
	outW := mon.Width
	outH := mon.Height
	if maxWidth > 0 && outW > maxWidth {
		outH = int(float64(outH) * float64(maxWidth) / float64(outW))
		outW = maxWidth
	}
	outW &= ^1
	outH &= ^1
	if outW < 320 {
		outW = 320
	}
	if outH < 240 {
		outH = 240
	}

	args := []string{
		"-hide_banner",
		"-loglevel", "warning",
		"-fflags", "nobuffer",
		"-flags", "low_delay",
	}

	// Use gdigrab with exact monitor offset & dimensions (supports multi-monitor reliably with cursor)
	// Or ddagrab for ultra-low-CPU DXGI capture on single/indexed output
	if info.CaptureInput == "ddagrab" && mon.Index >= 1 {
		idx := mon.Index - 1
		vf := fmt.Sprintf("ddagrab=output_idx=%d:framerate=%d:draw_mouse=1,hwdownload,format=bgra,scale=%d:%d:flags=lanczos,format=yuv420p",
			idx, fps, outW, outH)
		args = append(args, "-filter_complex", vf)
	} else {
		args = append(args,
			"-f", "gdigrab",
			"-framerate", strconv.Itoa(fps),
			"-draw_mouse", "1",
			"-offset_x", strconv.Itoa(mon.Left),
			"-offset_y", strconv.Itoa(mon.Top),
			"-video_size", fmt.Sprintf("%dx%d", mon.Width, mon.Height),
			"-i", "desktop",
			"-vf", fmt.Sprintf("scale=%d:%d:flags=lanczos,format=yuv420p", outW, outH),
		)
	}

	rateStr := fmt.Sprintf("%dk", bitrateKbps)
	bufStr := fmt.Sprintf("%dk", bitrateKbps/2)

	switch info.Encoder {
	case "h264_nvenc":
		args = append(args,
			"-c:v", "h264_nvenc",
			"-preset", "p1",
			"-tune", "ull",
			"-rc", "cbr",
			"-b:v", rateStr,
			"-maxrate", rateStr,
			"-bufsize", bufStr,
			"-g", strconv.Itoa(gop),
			"-bf", "0",
			"-zerolatency", "1",
			"-profile:v", "baseline",
		)
	case "h264_qsv":
		args = append(args,
			"-c:v", "h264_qsv",
			"-preset", "veryfast",
			"-look_ahead", "0",
			"-b:v", rateStr,
			"-maxrate", rateStr,
			"-bufsize", bufStr,
			"-g", strconv.Itoa(gop),
			"-bf", "0",
			"-profile:v", "baseline",
		)
	case "h264_amf":
		args = append(args,
			"-c:v", "h264_amf",
			"-usage", "ultralowlatency",
			"-quality", "speed",
			"-rc", "cbr",
			"-b:v", rateStr,
			"-maxrate", rateStr,
			"-bufsize", bufStr,
			"-g", strconv.Itoa(gop),
			"-bf", "0",
			"-profile:v", "constrained_baseline",
		)
	default:
		args = append(args,
			"-c:v", "libx264",
			"-preset", "ultrafast",
			"-tune", "zerolatency",
			"-b:v", rateStr,
			"-maxrate", rateStr,
			"-bufsize", bufStr,
			"-g", strconv.Itoa(gop),
			"-keyint_min", strconv.Itoa(fps),
			"-bf", "0",
			"-profile:v", "baseline",
			"-x264-params", "repeat-headers=1:scenecut=0",
		)
	}

	args = append(args, "-f", "h264", "pipe:1")
	return args
}

func startPlatformCapture(ctx context.Context, preferredEnc string, mon DisplayInfo, fps, bitrateKbps, maxWidth int, onFrame func(h264AccessUnit)) error {
	info := detectWindowsEncoder(preferredEnc)
	if !info.Ready {
		return fmt.Errorf("%s", info.Message)
	}
	// Multi-monitor captures always use gdigrab with exact virtual-desktop offset/size
	// to guarantee 1:1 coordinate alignment with EnumDisplayMonitors on hybrid GPUs.
	runOnce := func(useInfo encoderInfo) (int, error) {
		args := buildFFmpegCaptureArgs(useInfo, mon, fps, bitrateKbps, maxWidth)
		cmd := exec.CommandContext(ctx, useInfo.FFmpegPath, args...)
		cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: createNoWindowFlag}

		stdout, err := cmd.StdoutPipe()
		if err != nil {
			return 0, err
		}
		var stderrBuf bytes.Buffer
		cmd.Stderr = &stderrBuf

		if err := cmd.Start(); err != nil {
			return 0, fmt.Errorf("start ffmpeg failed: %w", err)
		}
		log.Printf("[capture] started pid=%d (%s/%s) %dx%d @ %dfps %dkbps", cmd.Process.Pid, useInfo.CaptureInput, useInfo.Encoder, mon.Width, mon.Height, fps, bitrateKbps)

		frames := 0
		streamErr := streamAnnexB(stdout, func(au h264AccessUnit) {
			frames++
			onFrame(au)
		})
		waitErr := cmd.Wait()
		if ctx.Err() != nil {
			return frames, nil
		}
		if streamErr != nil {
			return frames, streamErr
		}
		if waitErr != nil {
			errMsg := strings.TrimSpace(stderrBuf.String())
			if len(errMsg) > 300 {
				errMsg = errMsg[len(errMsg)-300:]
			}
			return frames, fmt.Errorf("ffmpeg exited: %v (%s)", waitErr, errMsg)
		}
		return frames, nil
	}

	attemptInfo := info
	if !mon.Main || mon.Left != 0 || mon.Top != 0 {
		attemptInfo.CaptureInput = "gdigrab"
	}
	frames, err := runOnce(attemptInfo)
	if ctx.Err() == nil && frames == 0 && attemptInfo.CaptureInput == "ddagrab" {
		log.Printf("[capture] ddagrab produced 0 frames (%v); falling back to gdigrab", err)
		attemptInfo.CaptureInput = "gdigrab"
		_, err = runOnce(attemptInfo)
	}
	return err
}
