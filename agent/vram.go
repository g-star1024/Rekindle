// VRAM 帧源：bochs PCI BAR0（线性 VRAM）直读。
// 依据（probe 实证）：GETFB 在 bochs 上返回 ENODEV（无 create_handle），
// 但 scanout 帧位于 VRAM 起始处（VGA CRTC start=0、dispi X/Y_OFFSET=0），
// BGRA(XR24) 紧凑排列，3.1MB 全帧读约 0.42ms。
package main

import (
	"fmt"
	"os"
	"strconv"
	"strings"
	"syscall"
	"unsafe"
)

const (
	drmIOCTLModeResources = 0xC04064A0
	drmIOCTLModeGetCrtc   = 0xC07C64A1
	// These are the 64-bit Linux DRM_MODE_GETFB and DRM_MODE_MAP_DUMB
	// ioctl encodings. They let the Android 11 agent map the current
	// virtio-gpu/KMS framebuffer when no Bochs PCI BAR exists.
	drmIOCTLModeGetFB   = 0xC01C64AD
	drmIOCTLModeMapDumb = 0xC02064B3
)

type drmModeCardRes struct {
	fbIDPtr, crtcIDPtr, connIDPtr, encIDPtr     uint64
	countFbs, countCrtcs, countConns, countEncs uint32
	minW, maxW, minH, maxH                      uint32
}

type drmModeModeInfo struct {
	clock                                      uint32
	hdisp, hsyncStart, hsyncEnd, htotal, hskew uint16
	vdisp, vsyncStart, vsyncEnd, vtotal, vscan uint16
	vrefresh, flags, typ                       uint32
	name                                       [32]byte
}

type drmModeCrtc struct {
	setConnPtr                                          uint64
	countConn, crtcID, fbID, x, y, gammaSize, modeValid uint32
	mode                                                drmModeModeInfo
}

type drmModeFB struct {
	fbID, width, height, pitch, bpp, depth, handle uint32
}

type drmModeMapDumb struct {
	handle uint32
	pad    uint32
	offset uint64
}

func ioctl(fd uintptr, req uintptr, arg unsafe.Pointer) error {
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, fd, req, uintptr(arg))
	if errno != 0 {
		return errno
	}
	return nil
}

// getMode 从 KMS GETCRTC 拿当前显示模式（宽/高/当前 fb_id）
func getMode() (w, h int, err error) {
	fd, err := syscall.Open("/dev/dri/card0", syscall.O_RDWR, 0)
	if err != nil {
		return 0, 0, err
	}
	defer syscall.Close(fd)

	var res drmModeCardRes
	if err = ioctl(uintptr(fd), drmIOCTLModeResources, unsafe.Pointer(&res)); err != nil {
		return 0, 0, err
	}
	n := res.countCrtcs
	if res.countConns > n {
		n = res.countConns
	}
	if res.countEncs > n {
		n = res.countEncs
	}
	if res.countFbs > n {
		n = res.countFbs
	}
	if n == 0 {
		return 0, 0, fmt.Errorf("no kms objects")
	}
	// 老内核 count 非零而 ptr 为 NULL 不判空（EFAULT），四类列表全部给缓冲
	buf := make([]uint32, 4*int(n))
	base := uint64(uintptr(unsafe.Pointer(&buf[0])))
	sz := uint64(n * 4)
	res.fbIDPtr, res.crtcIDPtr, res.connIDPtr, res.encIDPtr = base, base+sz, base+2*sz, base+3*sz
	if err = ioctl(uintptr(fd), drmIOCTLModeResources, unsafe.Pointer(&res)); err != nil {
		return 0, 0, err
	}
	for _, id := range buf[n : n+res.countCrtcs] {
		var crtc drmModeCrtc
		crtc.crtcID = id
		if err = ioctl(uintptr(fd), drmIOCTLModeGetCrtc, unsafe.Pointer(&crtc)); err == nil && crtc.fbID != 0 && crtc.mode.hdisp > 0 {
			return int(crtc.mode.hdisp), int(crtc.mode.vdisp), nil
		}
	}
	// virtio-gpu can expose a valid fbdev mode while the DRM CRTC's legacy
	// GETCRTC state is not populated yet (SurfaceFlinger owns the atomic
	// commit).  Prefer that kernel-reported geometry over failing the agent;
	// openDRMFramebuffer still validates and maps the active KMS framebuffer.
	if raw, readErr := os.ReadFile("/sys/class/graphics/fb0/virtual_size"); readErr == nil {
		parts := strings.Split(strings.TrimSpace(string(raw)), ",")
		if len(parts) == 2 {
			if w, wErr := strconv.Atoi(strings.TrimSpace(parts[0])); wErr == nil {
				if h, hErr := strconv.Atoi(strings.TrimSpace(parts[1])); hErr == nil && w > 0 && h > 0 {
					return w, h, nil
				}
			}
		}
	}
	return 0, 0, fmt.Errorf("no active crtc or fbdev mode")
}

type vramSource struct {
	vram []byte // BAR0 全量映射
	mmio []byte // BAR2 寄存器镜像（可为 nil）
	size int    // BAR0 大小
}

func findBochsPCI() (string, error) {
	devs, err := os.ReadDir("/sys/bus/pci/devices")
	if err != nil {
		return "", err
	}
	for _, d := range devs {
		p := "/sys/bus/pci/devices/" + d.Name()
		v, err1 := os.ReadFile(p + "/vendor")
		iv, err2 := os.ReadFile(p + "/device")
		if err1 != nil || err2 != nil {
			continue
		}
		if strings.TrimSpace(string(v)) == "0x1234" && strings.TrimSpace(string(iv)) == "0x1111" {
			return p, nil
		}
	}
	return "", fmt.Errorf("bochs pci dev (1234:1111) not found")
}

func barRange(devPath string, idx int) (uint64, uint64, error) {
	b, err := os.ReadFile(devPath + "/resource")
	if err != nil {
		return 0, 0, err
	}
	lines := strings.Split(string(b), "\n")
	if idx >= len(lines) {
		return 0, 0, fmt.Errorf("resource[%d] missing", idx)
	}
	f := strings.Fields(lines[idx])
	if len(f) < 2 {
		return 0, 0, fmt.Errorf("resource[%d] parse", idx)
	}
	start, _ := strconv.ParseUint(f[0], 0, 64)
	end, _ := strconv.ParseUint(f[1], 0, 64)
	return start, end, nil
}

func openVRAM() (*vramSource, error) {
	dev, err := findBochsPCI()
	if err != nil {
		// Android 11 uses virtio-gpu instead of the legacy Bochs VGA device.
		// Prefer the active KMS framebuffer and keep Bochs as the fast path for
		// Android 9. This is read-only and only runs inside the optional agent.
		return openDRMFramebuffer()
	}
	s0, e0, err := barRange(dev, 0)
	if err != nil || e0 <= s0 {
		return nil, fmt.Errorf("bar0 range: %v", err)
	}
	f0, err := syscall.Open(dev+"/resource0", syscall.O_RDWR, 0)
	if err != nil {
		return nil, fmt.Errorf("open resource0: %v", err)
	}
	size := int(e0 - s0 + 1)
	vram, err := syscall.Mmap(f0, 0, size, syscall.PROT_READ, syscall.MAP_SHARED)
	if err != nil {
		return nil, fmt.Errorf("mmap resource0: %v", err)
	}

	src := &vramSource{vram: vram, size: size}

	// BAR2（寄存器镜像，用于每帧读 VGA CRTC start 跟踪 scanout 偏移）；失败仅降级为固定 offset 0
	if s2, e2, err2 := barRange(dev, 2); err2 == nil && e2 > s2 {
		if f2, err2 := syscall.Open(dev+"/resource2", syscall.O_RDWR, 0); err2 == nil {
			if mmio, err2 := syscall.Mmap(f2, 0, int(e2-s2+1), syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED); err2 == nil {
				src.mmio = mmio
			}
		}
	}
	return src, nil
}

// openDRMFramebuffer maps the framebuffer currently attached to the active
// CRTC. virtio-gpu exposes a dumb/KMS buffer even though it has no PCI BAR0;
// mapping it avoids HMP screendump and preserves the RKFB tile protocol.
func openDRMFramebuffer() (*vramSource, error) {
	fd, err := syscall.Open("/dev/dri/card0", syscall.O_RDWR, 0)
	if err != nil {
		return nil, fmt.Errorf("open drm card0: %v", err)
	}
	defer syscall.Close(fd)
	var res drmModeCardRes
	if err = ioctl(uintptr(fd), drmIOCTLModeResources, unsafe.Pointer(&res)); err != nil {
		return nil, fmt.Errorf("drm resources: %v", err)
	}
	n := res.countCrtcs
	if res.countConns > n {
		n = res.countConns
	}
	if res.countEncs > n {
		n = res.countEncs
	}
	if res.countFbs > n {
		n = res.countFbs
	}
	if n == 0 {
		return nil, fmt.Errorf("drm has no kms objects")
	}
	ids := make([]uint32, 4*int(n))
	base := uint64(uintptr(unsafe.Pointer(&ids[0])))
	sz := uint64(n * 4)
	res.fbIDPtr, res.crtcIDPtr, res.connIDPtr, res.encIDPtr = base, base+sz, base+2*sz, base+3*sz
	if err = ioctl(uintptr(fd), drmIOCTLModeResources, unsafe.Pointer(&res)); err != nil {
		return nil, fmt.Errorf("drm resources list: %v", err)
	}
	var fbID uint32
	for _, id := range ids[n : n+res.countCrtcs] {
		var crtc drmModeCrtc
		crtc.crtcID = id
		if ioctl(uintptr(fd), drmIOCTLModeGetCrtc, unsafe.Pointer(&crtc)) == nil && crtc.fbID != 0 {
			fbID = crtc.fbID
			break
		}
	}
	if fbID == 0 {
		return nil, fmt.Errorf("drm has no active framebuffer")
	}
	var fb drmModeFB
	fb.fbID = fbID
	if err = ioctl(uintptr(fd), drmIOCTLModeGetFB, unsafe.Pointer(&fb)); err != nil {
		return nil, fmt.Errorf("drm getfb %d: %v", fbID, err)
	}
	if fb.width == 0 || fb.height == 0 || fb.pitch < fb.width*4 || fb.handle == 0 {
		return nil, fmt.Errorf("drm invalid framebuffer %dx%d pitch=%d bpp=%d handle=%d", fb.width, fb.height, fb.pitch, fb.bpp, fb.handle)
	}
	var mapDumb drmModeMapDumb
	mapDumb.handle = fb.handle
	if err = ioctl(uintptr(fd), drmIOCTLModeMapDumb, unsafe.Pointer(&mapDumb)); err != nil {
		return nil, fmt.Errorf("drm map dumb %d: %v", fb.handle, err)
	}
	size := int(fb.pitch * fb.height)
	mem, err := syscall.Mmap(fd, int64(mapDumb.offset), size, syscall.PROT_READ, syscall.MAP_SHARED)
	if err != nil {
		return nil, fmt.Errorf("drm mmap framebuffer: %v", err)
	}
	return &vramSource{vram: mem, size: size}, nil
}

// startOffset 当前 scanout 起始字节偏移。
// VGA CRTC start regs（0x0c/0x0d），镜像在 BAR2 mmio 0x414/0x415（0x400+(port-0x3c0)）。
// 实测静态=0（帧在 VRAM 0 处）；若 page flip 导致变化，regs 是唯一廉价感知途径。
// 单位未经非零样本校准：越界则回退 0。
func (v *vramSource) startOffset(frameLen int) int {
	if len(v.mmio) < 0x600 {
		return 0
	}
	v.mmio[0x414] = 0x0c
	hi := v.mmio[0x415]
	v.mmio[0x414] = 0x0d
	lo := v.mmio[0x415]
	off := int(hi)<<8 | int(lo)
	if off < 0 || off+frameLen > len(v.vram) || off%4 != 0 {
		return 0
	}
	return off
}
