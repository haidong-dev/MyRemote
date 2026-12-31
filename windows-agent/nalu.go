package main

import (
	"bytes"
	"io"
)

var (
	startCode4 = []byte{0x00, 0x00, 0x00, 0x01}
	startCode3 = []byte{0x00, 0x00, 0x01}
)

// h264AccessUnit represents one complete Annex-B encoded video frame ready for WebRTC WriteSample.
type h264AccessUnit struct {
	Data       []byte
	IsKeyframe bool
}

// annexBAssembler parses a continuous Annex-B H.264 byte stream into complete Access Units,
// caching the latest SPS (7) and PPS (8) and ensuring every IDR (5) keyframe starts with SPS+PPS
// so both iOS VideoToolbox and Chrome/Edge WebRTC decoders recover instantly on frame 1.
type annexBAssembler struct {
	lastSPS []byte
	lastPPS []byte
	pending []byte
	hasVCL  bool
	isIDR   bool
}

func (a *annexBAssembler) pushNALU(nalu []byte, emit func(h264AccessUnit)) {
	if len(nalu) == 0 {
		return
	}
	nalType := nalu[0] & 0x1F

	// Access Unit Delimiter (9) cleanly finishes any buffered picture
	if nalType == 9 {
		a.flush(emit)
		return
	}

	// Cache SPS (7) and PPS (8)
	if nalType == 7 {
		if a.hasVCL {
			a.flush(emit)
		}
		a.lastSPS = append(a.lastSPS[:0], nalu...)
		return
	}
	if nalType == 8 {
		if a.hasVCL {
			a.flush(emit)
		}
		a.lastPPS = append(a.lastPPS[:0], nalu...)
		return
	}
	// Skip filler data (12)
	if nalType == 12 {
		return
	}

	// SEI (6) before a new picture flushes previous picture first
	if nalType == 6 {
		if a.hasVCL {
			a.flush(emit)
		}
		a.pending = append(a.pending, startCode4...)
		a.pending = append(a.pending, nalu...)
		return
	}

	isVCL := nalType >= 1 && nalType <= 5
	if isVCL && a.hasVCL {
		// Check first_mb_in_slice == 0 (MSB of second byte is 1 in Exp-Golomb for 0) -> new picture started
		if len(nalu) > 1 && (nalu[1]&0x80) != 0 {
			a.flush(emit)
		}
	}

	if nalType == 5 {
		a.isIDR = true
	}
	if isVCL {
		a.hasVCL = true
	}
	a.pending = append(a.pending, startCode4...)
	a.pending = append(a.pending, nalu...)
}

func (a *annexBAssembler) flush(emit func(h264AccessUnit)) {
	if !a.hasVCL || len(a.pending) == 0 {
		a.pending = a.pending[:0]
		a.hasVCL = false
		a.isIDR = false
		return
	}

	var out []byte
	if a.isIDR {
		total := len(a.pending)
		if len(a.lastSPS) > 0 {
			total += 4 + len(a.lastSPS)
		}
		if len(a.lastPPS) > 0 {
			total += 4 + len(a.lastPPS)
		}
		out = make([]byte, 0, total)
		if len(a.lastSPS) > 0 {
			out = append(out, startCode4...)
			out = append(out, a.lastSPS...)
		}
		if len(a.lastPPS) > 0 {
			out = append(out, startCode4...)
			out = append(out, a.lastPPS...)
		}
		out = append(out, a.pending...)
	} else {
		out = make([]byte, len(a.pending))
		copy(out, a.pending)
	}

	au := h264AccessUnit{Data: out, IsKeyframe: a.isIDR}
	a.pending = a.pending[:0]
	a.hasVCL = false
	a.isIDR = false
	emit(au)
}

// findNextStartCode returns (index, codeLen) of the first Annex-B start code at or after offset.
func findNextStartCode(buf []byte, offset int) (int, int) {
	n := len(buf)
	for i := offset; i+3 <= n; {
		idx := bytes.IndexByte(buf[i:], 0x00)
		if idx < 0 {
			return -1, 0
		}
		pos := i + idx
		if pos+4 <= n && buf[pos+1] == 0x00 && buf[pos+2] == 0x00 && buf[pos+3] == 0x01 {
			return pos, 4
		}
		if pos+3 <= n && buf[pos+1] == 0x00 && buf[pos+2] == 0x01 {
			return pos, 3
		}
		i = pos + 1
	}
	return -1, 0
}

// streamAnnexB reads a continuous Annex-B H.264 stream from r and emits complete Access Units.
func streamAnnexB(r io.Reader, emit func(h264AccessUnit)) error {
	var asm annexBAssembler
	readBuf := make([]byte, 64*1024)
	var acc []byte

	for {
		n, err := r.Read(readBuf)
		if n > 0 {
			acc = append(acc, readBuf[:n]...)
			for {
				s1, l1 := findNextStartCode(acc, 0)
				if s1 < 0 {
					// Retain at most 3 trailing bytes in case a start code splits across reads
					if len(acc) > 3 {
						acc = append(acc[:0], acc[len(acc)-3:]...)
					}
					break
				}
				s2, _ := findNextStartCode(acc, s1+l1)
				if s2 < 0 {
					if s1 > 0 {
						acc = append(acc[:0], acc[s1:]...)
					}
					break
				}
				nalu := acc[s1+l1 : s2]
				// Trim trailing zero padding bytes before next 4-byte start code
				for len(nalu) > 0 && nalu[len(nalu)-1] == 0x00 {
					nalu = nalu[:len(nalu)-1]
				}
				asm.pushNALU(nalu, emit)
				acc = append(acc[:0], acc[s2:]...)
			}
		}
		if err != nil {
			// Emit any final buffered NALU on EOF
			if s1, l1 := findNextStartCode(acc, 0); s1 >= 0 && s1+l1 < len(acc) {
				nalu := acc[s1+l1:]
				for len(nalu) > 0 && nalu[len(nalu)-1] == 0x00 {
					nalu = nalu[:len(nalu)-1]
				}
				asm.pushNALU(nalu, emit)
			}
			asm.flush(emit)
			if err == io.EOF {
				return nil
			}
			return err
		}
	}
}
