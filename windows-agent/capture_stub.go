//go:build !windows

package main

import (
	"context"
	"fmt"
)

type encoderInfo struct {
	FFmpegPath   string `json:"ffmpeg_path"`
	Encoder      string `json:"encoder"`
	CaptureInput string `json:"capture_input"`
	Ready        bool   `json:"ready"`
	Message      string `json:"message"`
}

func detectWindowsEncoder(preferred string) encoderInfo {
	return encoderInfo{
		Encoder:      "stub",
		CaptureInput: "stub",
		Ready:        false,
		Message:      "Windows capture only runs on Windows",
	}
}

func startPlatformCapture(ctx context.Context, preferredEnc string, mon DisplayInfo, fps, bitrateKbps, maxWidth int, onFrame func(h264AccessUnit)) error {
	<-ctx.Done()
	return fmt.Errorf("stub capture stopped")
}
