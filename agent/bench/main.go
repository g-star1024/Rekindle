// bench: 定位 agent VRAM copy 慢的根因
// v2: 全要素复刻 agent 循环（copy + 192tile 脏检测 + swap + pacing sleep），二分删减定位
package main

import (
	"bytes"
	"fmt"
	"os"
	"syscall"
	"time"
)

const (
	W        = 1024
	H        = 768
	frameLen = W * H * 4
	tile     = 64
	tilesX   = W / tile
	tilesY   = H / tile
	stride   = W * 4
)

func mmapFile(path string, size int, prot int) []byte {
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		fmt.Fprintf(os.Stderr, "open %s: %v\n", path, err)
		os.Exit(1)
	}
	defer f.Close()
	b, err := syscall.Mmap(int(f.Fd()), 0, size, prot, syscall.MAP_SHARED)
	if err != nil {
		fmt.Fprintf(os.Stderr, "mmap %s: %v\n", path, err)
		os.Exit(1)
	}
	return b
}

func readStart(mmio []byte) int {
	mmio[0x414] = 0x0c
	hi := int(mmio[0x415])
	mmio[0x414] = 0x0d
	lo := int(mmio[0x415])
	return (hi << 8) | lo
}

// 复刻 agent 主循环。doMmio/doDetect/doSleep 可开关。
func run(label string, frames int, vram, mmio []byte, doMmio, doDetect, doSleep bool) {
	cur := make([]byte, frameLen)
	prev := make([]byte, frameLen)
	for i := range prev {
		prev[i] = 0xAA
	}
	var mmioNs, copyNs int64
	dirtyTotal := 0
	for f := 0; f < frames; f++ {
		t0 := time.Now()
		off := 0
		if doMmio {
			t := time.Now()
			off = readStart(mmio) * 4 // 同 agent 的换算尝试
			mmioNs += time.Since(t).Nanoseconds()
			if off < 0 || off+frameLen > len(vram) {
				off = 0
			}
		}
		t := time.Now()
		copy(cur, vram[off:off+frameLen])
		copyNs += time.Since(t).Nanoseconds()
		if doDetect {
			for ty := 0; ty < tilesY; ty++ {
				y0 := ty * tile
				for tx := 0; tx < tilesX; tx++ {
					x0 := tx * tile
					same := true
					for y := y0; y < y0+tile; y++ {
						o := y*stride + x0*4
						if !bytes.Equal(cur[o:o+tile*4], prev[o:o+tile*4]) {
							same = false
							break
						}
					}
					if !same {
						dirtyTotal++
					}
				}
			}
		}
		cur, prev = prev, cur
		if doSleep {
			if dt := time.Since(t0); dt < 33*time.Millisecond {
				time.Sleep(33*time.Millisecond - dt)
			}
		}
	}
	fmt.Printf("%s: copy %.2f ms, mmio %.2f ms (脏块累计 %d)\n",
		label, float64(copyNs)/float64(frames)/1e6, float64(mmioNs)/float64(frames)/1e6, dirtyTotal)
}

func main() {
	vram := mmapFile("/sys/bus/pci/devices/0000:00:01.0/resource0", 16*1024*1024, syscall.PROT_READ)
	mmio := mmapFile("/sys/bus/pci/devices/0000:00:01.0/resource2", 4096, syscall.PROT_READ|syscall.PROT_WRITE)
	warm := make([]byte, frameLen)
	copy(warm, vram[0:frameLen])
	_ = readStart(mmio)

	run("1 全复刻 mmio+检测+sleep", 60, vram, mmio, true, true, true)
	run("2 无sleep mmio+检测      ", 60, vram, mmio, true, true, false)
	run("3 无检测 mmio+sleep      ", 60, vram, mmio, true, false, true)
	run("4 纯copy+sleep           ", 60, vram, mmio, false, false, true)
	run("5 纯copy全速             ", 60, vram, mmio, false, false, false)
}
