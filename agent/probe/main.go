// rekindle-probe v3：bochs VRAM 直读验证
// GETFB 已证死（bochs 无 create_handle → ENODEV）→ 改 tap PCI BAR0（线性 VRAM）
// ① sysfs resource0 mmap 可行性 ② 定位 scanout 偏移（dispi/VGA 寄存器 + 像素特征）
// ③ 帧大区域读速
package main

import (
	"fmt"
	"os"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

const (
	drmIOCTLModeResources = 0xC04064A0
	drmIOCTLModeGetCrtc   = 0xC07C64A1
)

type drmModeCardRes struct {
	fbIDPtr, crtcIDPtr, connIDPtr, encIDPtr uint64
	countFbs, countCrtcs, countConns, countEncs uint32
	minW, maxW, minH, maxH uint32
}

type drmModeModeInfo struct { // u16 域，修正 v1 的全 u32 误读
	clock                          uint32
	hdisp, hsyncStart, hsyncEnd, htotal, hskew uint16
	vdisp, vsyncStart, vsyncEnd, vtotal, vscan uint16
	vrefresh, flags, typ           uint32
	name                           [32]byte
}

type drmModeCrtc struct {
	setConnPtr uint64
	countConn, crtcID, fbID, x, y, gammaSize, modeValid uint32
	mode drmModeModeInfo
}

func ioctl(fd uintptr, req uintptr, arg unsafe.Pointer) error {
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, req, uintptr(arg))
	if errno != 0 {
		return errno
	}
	return nil
}

func findBochs() string {
	devs, _ := os.ReadDir("/sys/bus/pci/devices")
	for _, d := range devs {
		v, err1 := os.ReadFile("/sys/bus/pci/devices/" + d.Name() + "/vendor")
		iv, err2 := os.ReadFile("/sys/bus/pci/devices/" + d.Name() + "/device")
		if err1 != nil || err2 != nil {
			continue
		}
		if strings.TrimSpace(string(v)) == "0x1234" && strings.TrimSpace(string(iv)) == "0x1111" {
			return "/sys/bus/pci/devices/" + d.Name()
		}
	}
	return ""
}

func barAddr(path string, idx int) (start, end uint64) {
	b, err := os.ReadFile(path + "/resource")
	if err != nil {
		return 0, 0
	}
	lines := strings.Split(string(b), "\n")
	if idx >= len(lines) {
		return 0, 0
	}
	f := strings.Fields(lines[idx])
	if len(f) < 2 {
		return 0, 0
	}
	start, _ = strconv.ParseUint(f[0], 0, 64)
	end, _ = strconv.ParseUint(f[1], 0, 64)
	return
}

func main() {
	// ---- 1. 真实分辨率（修好的 modeinfo）----
	fd, err := syscall.Open("/dev/dri/card0", syscall.O_RDWR, 0)
	if err != nil {
		fmt.Printf("open card0 FAIL: %v\n", err)
		os.Exit(1)
	}
	var res drmModeCardRes
	if err := ioctl(uintptr(fd), drmIOCTLModeResources, unsafe.Pointer(&res)); err != nil {
		fmt.Printf("GETRESOURCES FAIL: %v\n", err)
		os.Exit(1)
	}
	n := res.countCrtcs
	if res.countConns > n {
		n = res.countConns
	}
	if res.countEncs > n {
		n = res.countEncs
	}
	buf := make([]uint32, 4*int(n)+1)
	base := uint64(uintptr(unsafe.Pointer(&buf[0])))
	sz := uint64(n * 4)
	res.fbIDPtr, res.crtcIDPtr, res.connIDPtr, res.encIDPtr = base, base+sz, base+2*sz, base+3*sz
	if err := ioctl(uintptr(fd), drmIOCTLModeResources, unsafe.Pointer(&res)); err != nil {
		fmt.Printf("GETRESOURCES(list) FAIL: %v\n", err)
		os.Exit(1)
	}
	var crtc drmModeCrtc
	for _, id := range buf[n : n+res.countCrtcs] {
		crtc = drmModeCrtc{crtcID: id}
		if err := ioctl(uintptr(fd), drmIOCTLModeGetCrtc, unsafe.Pointer(&crtc)); err == nil && crtc.fbID != 0 {
			break
		}
	}
	syscall.Close(fd)
	W, H := int(crtc.mode.hdisp), int(crtc.mode.vdisp)
	fmt.Printf("mode: %dx%d fb_id=%d\n", W, H, crtc.fbID)
	if W == 0 || H == 0 {
		fmt.Println("no active mode")
		os.Exit(1)
	}

	// ---- 2. PCI BAR mmap ----
	dev := findBochs()
	if dev == "" {
		fmt.Println("bochs pci dev not found")
		os.Exit(1)
	}
	fmt.Println("pci:", dev)
	s0, e0 := barAddr(dev, 0)
	s2, e2 := barAddr(dev, 2)
	fmt.Printf("BAR0 %#x-%#x (%d MB)  BAR2 %#x-%#x\n", s0, e0, (e0-s0+1)>>20, s2, e2)

	f0, err := syscall.Open(dev+"/resource0", syscall.O_RDWR, 0)
	if err != nil {
		fmt.Printf("open resource0 FAIL: %v\n", err)
		os.Exit(1)
	}
	vramSize := int(e0 - s0 + 1)
	vram, err := syscall.Mmap(f0, 0, vramSize, syscall.PROT_READ, syscall.MAP_SHARED)
	if err != nil {
		fmt.Printf("mmap resource0 FAIL: %v\n", err)
		os.Exit(1)
	}
	fmt.Printf("resource0 mmap ok: %d bytes\n", len(vram))

	f2, err := syscall.Open(dev+"/resource2", syscall.O_RDWR, 0)
	if err != nil {
		fmt.Printf("open resource2 FAIL: %v (寄存器镜像不可用则只靠像素特征)\n", err)
	}
	var mmio []byte
	if err == nil {
		mmio, err = syscall.Mmap(f2, 0, int(e2-s2+1), syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED)
		if err != nil {
			fmt.Printf("mmap resource2 FAIL: %v\n", err)
		}
	}

	// ---- 3. 寄存器快照：dispi u16 表 + VGA CRTC start ----
	if len(mmio) >= 0x600 {
		fmt.Println("dispi regs (idx:val):")
		for i := 0; i < 12; i++ {
			v := uint16(mmio[0x500+i*2]) | uint16(mmio[0x500+i*2+1])<<8
			fmt.Printf("  [%d]=%d (0x%x)\n", i, v, v)
		}
		// VGA CRTC：index→0x414 data→0x415（mmio 0x400+(port-0x3c0)）
		mmio[0x414] = 0x0c
		hi := mmio[0x415]
		mmio[0x414] = 0x0d
		lo := mmio[0x415]
		start := uint32(hi)<<8 | uint32(lo)
		fmt.Printf("VGA CRTC start regs: hi=%d lo=%d → raw=%d (x2=%d x4=%d)\n",
			hi, lo, start, start*2, start*4)
	}

	// ---- 4. scanout 偏移定位：XR24 特征扫描 ----
	// XR24 帧：每 4 字节第 3 字节（X）取值一致；在 pitch 整数倍候选处检测
	pitch := W * 4
	frameSize := pitch * H
	type cand struct {
		off   int
		score int
	}
	var cands []cand
	for off := 0; off+frameSize <= len(vram) && off <= 32<<20; off += pitch {
		score := 0
		for y := 0; y < H; y += H / 8 {
			row := off + y*pitch
			for x := 0; x < W; x += W / 16 {
				b := vram[row+x*4+3]
				if b == 0x00 || b == 0xff {
					score++
				}
			}
		}
		if score > 0 {
			cands = append(cands, cand{off, score})
		}
	}
	fmt.Printf("scanout 候选偏移（score 满分 128）: 共 %d 个\n", len(cands))
	shown := 0
	for _, c := range cands {
		if c.score >= 100 && shown < 6 {
			p := vram[c.off : c.off+16]
			fmt.Printf("  off=%#x score=%d px[0..3]=%02x %02x %02x %02x | %02x %02x %02x %02x\n",
				c.off, c.score, p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7])
			shown++
		}
	}

	// ---- 5. 读速：帧大区域连续读 ----
	if len(cands) > 0 {
		off := cands[0].off
		dst := make([]byte, frameSize)
		copy(dst, vram[off:off+frameSize]) // 预热
		var total time.Duration
		for i := 0; i < 20; i++ {
			t := time.Now()
			copy(dst, vram[off:off+frameSize])
			total += time.Since(t)
		}
		fmt.Printf("帧读(%d字节 @%#x): 平均 %v → 理论上限 %.0f fps\n",
			frameSize, off, total/20, 20/total.Seconds())
	}
	os.Exit(0)
}
