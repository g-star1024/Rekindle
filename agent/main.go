// rekindle-agent: W11 guest 内帧生产者
// 帧源：bochs PCI BAR0 VRAM 直读（SF 合成后的 scanout 帧），脏 tile 增量经 TCP 或 virtio-serial 推给 host。
// 协议（全小端）：
//
//	banner: "RKFB" ver u32, width u32, height u32, bpp u32, tile u32, tilesX u32, tilesY u32
//	frame:  seq u32, dirtyCount u32, [tileIndex u32, tilePayload]*dirtyCount
//
// 像素序：agent 原样转发 VRAM；当前 Android 9 bochs scanout 由 host 按实测 RGBA 字节序上屏。
// 构建: GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -o rekindle-agent .
package main

import (
	"bufio"
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"time"
)

var (
	host          = flag.String("host", "10.0.2.2", "host 地址（slirp 网关）")
	port          = flag.Int("port", 18999, "host 接收端口")
	serial        = flag.String("serial", "", "virtio-serial 设备路径（设置后绕开 slirp TCP）")
	fps           = flag.Int("fps", 30, "目标帧率")
	tileSize      = flag.Int("tile", 64, "tile 边长（像素）")
	width         = flag.Int("w", 0, "宽（0=从 KMS 读）")
	height        = flag.Int("h", 0, "高（0=从 KMS 读）")
	notcp         = flag.Bool("notcp", false, "调测：不连 TCP 不发送，仅读帧+检测")
	benchFull     = flag.Bool("bench-full", false, "调测：每轮发送全部 tile，测量满帧传输上限")
	compressTiles = flag.Bool("compress", false, "候选：对每个脏 tile 使用 zlib 压缩后发送")
	compressFull  = flag.Bool("compress-full", false, "候选：全脏帧使用一个 zlib 包发送（RKFB v3）")
)

func detectGeometry() (w, h int) {
	w, h = *width, *height
	if w == 0 || h == 0 {
		if kw, kh, err := getMode(); err == nil {
			w, h = kw, kh
		}
	}
	return
}

func connect() io.WriteCloser {
	for {
		if *serial != "" {
			c, err := os.OpenFile(*serial, os.O_WRONLY, 0)
			if err == nil {
				return c
			}
			fmt.Fprintf(os.Stderr, "[agent] open virtio-serial %s: %v, 1s 后重试\n", *serial, err)
		} else {
			c, err := net.DialTimeout("tcp", fmt.Sprintf("%s:%d", *host, *port), 2*time.Second)
			if err == nil {
				if tc, ok := c.(*net.TCPConn); ok {
					tc.SetNoDelay(true)
					tc.SetWriteBuffer(1 << 20)
				}
				return c
			}
			fmt.Fprintf(os.Stderr, "[agent] connect %v, 1s 后重试\n", err)
		}
		time.Sleep(time.Second)
	}
}

func main() {
	flag.Parse()
	w, h := detectGeometry()
	if w <= 0 || h <= 0 {
		fmt.Fprintf(os.Stderr, "[agent] 帧参数无效 w=%d h=%d\n", w, h)
		os.Exit(1)
	}
	const bpp = 32 // bochs XR24
	pxBytes := 4
	stride := w * pxBytes // 紧凑排列（已实测 stride=width*4）
	fbLen := stride * h

	src, err := openVRAM()
	if err != nil {
		fmt.Fprintf(os.Stderr, "[agent] 打开 VRAM 失败: %v（需 root）\n", err)
		os.Exit(1)
	}
	if fbLen > src.size {
		fmt.Fprintf(os.Stderr, "[agent] 帧 %d 字节超出 VRAM %d\n", fbLen, src.size)
		os.Exit(1)
	}

	tile := *tileSize
	tilesX := (w + tile - 1) / tile
	tilesY := (h + tile - 1) / tile
	tileCount := tilesX * tilesY

	fmt.Fprintf(os.Stderr, "[agent] vram %dx%d bpp=%d %d字节, tile %dx%d 共%d块, 目标 %dfps, bar2镜像=%v\n",
		w, h, bpp, fbLen, tilesX, tilesY, tileCount, *fps, src.mmio != nil)

	cur := make([]byte, fbLen)
	prev := make([]byte, fbLen)
	// prev 置脏，保证首帧全量
	for i := range prev {
		prev[i] = 0xAA
	}

	seq := uint32(0)

	// 连接 + banner（每次（重）连都必须重发，host 端按新连接期待 banner）
	var conn io.WriteCloser
	var bw *bufio.Writer
	if !*notcp {
		conn = connect()
		for {
			if err = writeBanner(conn, w, h, bpp, tile, tilesX, tilesY, *compressTiles, *compressFull); err == nil {
				break
			}
			fmt.Fprintf(os.Stderr, "[agent] banner 发送失败: %v，重连\n", err)
			conn.Close()
			conn = connect()
		}
	}

	frameHdr := make([]byte, 8)
	// A 64x64 tile is strided in the scanout framebuffer.  Aggregate its rows
	// into one reusable payload before writing so a full frame uses one write per
	// tile instead of one write per row (~33k writes at 1920x1080).
	tilePayload := make([]byte, tile*tile*pxBytes)
	// Include the tile index in the same buffered write as its payload.  This
	// keeps the frame stream identical while removing one Write call per dirty
	// tile from the hot path.
	tilePacket := make([]byte, 4+tile*tile*pxBytes)
	// Reuse the dirty-tile index backing array across frames.  Allocating a
	// fresh slice at the target cadence made the scanout agent periodically
	// enter GC exactly while the guest was producing a new frame.  The slice is
	// only a work list; its contents are consumed before the next iteration.
	dirtyTiles := make([]int, 0, tileCount)
	interval := time.Second / time.Duration(*fps)

	// bufio 聚合发送：避免逐行小 write 的 syscall 风暴（每帧可达上万次）
	if !*notcp {
		bw = bufio.NewWriterSize(conn, 1<<20)
	}

	// 统计：采集/检测/处理/pacing 按循环取均值，写缓冲/Flush 按发送帧取均值。
	var statFrames, statBytes, statReadUs, statMmioUs, statCopyUs int64
	var statDetectUs, statWriteUs, statFlushUs, statWorkUs, statSleepUs int64
	var statDirty, statLoops int64
	statStart := time.Now()

	for {
		t0 := time.Now()

		// 1. 读全帧（VRAM scanout 区域 → cur），mmio/copy 分步计时
		r0 := time.Now()
		off := src.startOffset(fbLen)
		mmioUs := time.Since(r0).Microseconds()
		r1 := time.Now()
		copy(cur, src.vram[off:off+fbLen])
		copyUs := time.Since(r1).Microseconds()
		readUs := mmioUs + copyUs

		// 2. 脏 tile 检测
		d0 := time.Now()
		dirty := dirtyTiles[:0]
		for ty := 0; ty < tilesY; ty++ {
			y0 := ty * tile
			y1 := y0 + tile
			if y1 > h {
				y1 = h
			}
			for tx := 0; tx < tilesX; tx++ {
				x0 := tx * tile
				x1 := x0 + tile
				if x1 > w {
					x1 = w
				}
				same := true
				for y := y0; y < y1; y++ {
					off := y*stride + x0*pxBytes
					end := y*stride + x1*pxBytes
					if !bytes.Equal(cur[off:end], prev[off:end]) {
						same = false
						break
					}
				}
				if !same {
					dirty = append(dirty, ty*tilesX+tx)
				}
			}
		}
		if *benchFull {
			dirty = dirty[:0]
			for i := 0; i < tileCount; i++ {
				dirty = append(dirty, i)
			}
		}
		dirtyTiles = dirty
		detectUs := time.Since(d0).Microseconds()

		// 3. 推送（仅脏块；bench-full 时全量）；写缓冲与最终 Flush 分开计时。
		writeUs, flushUs := int64(0), int64(0)
		if !*notcp && len(dirty) > 0 {
			w0 := time.Now()
			binary.LittleEndian.PutUint32(frameHdr[0:], seq)
			binary.LittleEndian.PutUint32(frameHdr[4:], uint32(len(dirty)))
			if _, err = bw.Write(frameHdr); err == nil {
				if *compressFull && len(dirty) == tileCount {
					var compressed bytes.Buffer
					// The full-frame packet is a latency-bound bootstrap path.  The
					// default zlib level spends tens of milliseconds on an 8 MB
					// scanout; BestSpeed keeps the packet small enough for the
					// virtio-serial burst without moving the bottleneck into CPU.
					zw, zerr := zlib.NewWriterLevel(&compressed, zlib.BestSpeed)
					if zerr != nil {
						err = zerr
					}
					if err == nil {
						_, err = zw.Write(cur)
					}
					if err == nil {
						err = zw.Close()
					} else if zw != nil {
						_ = zw.Close()
					}
					if err == nil {
						var compressedLen [4]byte
						binary.LittleEndian.PutUint32(compressedLen[:], uint32(compressed.Len()))
						if _, err = bw.Write(compressedLen[:]); err == nil {
							// Flush in bounded chunks so a large/random frame cannot
							// fill QEMU's virtio-serial queue before the host drains it.
							err = writeChunked(bw, compressed.Bytes(), 32<<10)
						}
						statBytes += int64(4 + compressed.Len())
					}
				}
				wholeFrameWritten := *compressFull && len(dirty) == tileCount && err == nil
				if !wholeFrameWritten {
					for _, ti := range dirty {
						tx, ty := ti%tilesX, ti/tilesX
						x0, y0 := tx*tile, ty*tile
						x1, y1 := x0+tile, y0+tile
						if x1 > w {
							x1 = w
						}
						if y1 > h {
							y1 = h
						}
						binary.LittleEndian.PutUint32(tilePacket[:4], uint32(ti))
						payloadLen := 0
						for y := y0; y < y1 && err == nil; y++ {
							off := y*stride + x0*pxBytes
							end := y*stride + x1*pxBytes
							rowBytes := end - off
							copy(tilePayload[payloadLen:payloadLen+rowBytes], cur[off:end])
							payloadLen += rowBytes
						}
						if err == nil {
							if *compressTiles {
								var compressed bytes.Buffer
								zw := zlib.NewWriter(&compressed)
								if _, err = zw.Write(tilePayload[:payloadLen]); err == nil {
									err = zw.Close()
								} else {
									_ = zw.Close()
								}
								if err == nil {
									binary.LittleEndian.PutUint32(tilePacket[:4], uint32(ti)|0x80000000)
									var compressedLen [4]byte
									binary.LittleEndian.PutUint32(compressedLen[:], uint32(compressed.Len()))
									if _, err = bw.Write(tilePacket[:4]); err == nil {
										if _, err = bw.Write(compressedLen[:]); err == nil {
											_, err = bw.Write(compressed.Bytes())
										}
									}
									statBytes += int64(8 + compressed.Len())
								}
							} else {
								copy(tilePacket[4:4+payloadLen], tilePayload[:payloadLen])
								_, err = bw.Write(tilePacket[:4+payloadLen])
								statBytes += int64(4 + payloadLen)
							}
						}
						if err != nil {
							break
						}
					}
				}
			}
			writeUs = time.Since(w0).Microseconds()
			if err == nil {
				f0 := time.Now()
				err = bw.Flush()
				flushUs = time.Since(f0).Microseconds()
			}
			if err != nil {
				fmt.Fprintf(os.Stderr, "[agent] 发送失败 %v，重连\n", err)
				conn.Close()
				conn = connect()
				bw.Reset(conn)
				if err = writeBanner(conn, w, h, bpp, tile, tilesX, tilesY, *compressTiles, *compressFull); err != nil {
					fmt.Fprintf(os.Stderr, "[agent] banner 发送失败: %v\n", err)
				}
				// 重连后下一帧全量
				for i := range prev {
					prev[i] = 0xAA
				}
				seq++
				continue
			}
			statBytes += 8
			statFrames++
			statDirty += int64(len(dirty))
		}

		// 4. prev = cur
		cur, prev = prev, cur
		seq++
		workUs := time.Since(t0).Microseconds()

		// 5. pacing，并记录实际睡眠时长。
		sleepUs := int64(0)
		if dt := time.Since(t0); dt < interval {
			s0 := time.Now()
			time.Sleep(interval - dt)
			sleepUs = time.Since(s0).Microseconds()
		}

		statLoops++
		statReadUs += readUs
		statMmioUs += mmioUs
		statCopyUs += copyUs
		statDetectUs += detectUs
		statWriteUs += writeUs
		statFlushUs += flushUs
		statWorkUs += workUs
		statSleepUs += sleepUs

		// 6. 统计输出（每 5s）
		if el := time.Since(statStart); el >= 5*time.Second {
			loops := float64(max(statLoops, 1))
			frames := float64(max(statFrames, 1))
			fmt.Fprintf(os.Stderr, "[agent] stat: 发送 %.1f fps, %.2f MB/s, 平均脏块 %.0f/%d\n",
				float64(statFrames)/el.Seconds(),
				float64(statBytes)/el.Seconds()/1048576,
				float64(statDirty)/frames, tileCount)
			fmt.Fprintf(os.Stderr, "[agent] timing: fb读 %.2f ms (mmio %.2f copy %.2f), 脏检 %.2f, 处理 %.2f, pacing %.2f /循环; 写缓冲 %.2f, Flush %.2f /发送帧\n",
				float64(statReadUs)/loops/1000,
				float64(statMmioUs)/loops/1000,
				float64(statCopyUs)/loops/1000,
				float64(statDetectUs)/loops/1000,
				float64(statWorkUs)/loops/1000,
				float64(statSleepUs)/loops/1000,
				float64(statWriteUs)/frames/1000,
				float64(statFlushUs)/frames/1000)
			statFrames, statBytes, statReadUs, statMmioUs, statCopyUs = 0, 0, 0, 0, 0
			statDetectUs, statWriteUs, statFlushUs, statWorkUs, statSleepUs = 0, 0, 0, 0, 0
			statDirty, statLoops = 0, 0
			statStart = time.Now()
		}
	}
}

// writeBanner 发送 32 字节协议头。每次新连接必须先发 banner，host 端按此同步帧边界。
func writeBanner(c io.Writer, w, h, bpp, tile, tilesX, tilesY int, compressed, compressedFull bool) error {
	hdr := make([]byte, 32)
	copy(hdr, "RKFB")
	version := uint32(1)
	if compressedFull {
		version = 3
	} else if compressed {
		version = 2
	}
	binary.LittleEndian.PutUint32(hdr[4:], version)
	binary.LittleEndian.PutUint32(hdr[8:], uint32(w))
	binary.LittleEndian.PutUint32(hdr[12:], uint32(h))
	binary.LittleEndian.PutUint32(hdr[16:], uint32(bpp))
	binary.LittleEndian.PutUint32(hdr[20:], uint32(tile))
	binary.LittleEndian.PutUint32(hdr[24:], uint32(tilesX))
	binary.LittleEndian.PutUint32(hdr[28:], uint32(tilesY))
	_, err := c.Write(hdr)
	return err
}

// writeChunked keeps the virtio-serial producer below the chardev's small
// packet/window size. A single multi-megabyte Write can be accepted by the
// guest file descriptor while QEMU queues the remainder indefinitely; the
// host then sees only the banner and compositor RSS grows without bound.
func writeChunked(bw *bufio.Writer, data []byte, chunk int) error {
	if chunk <= 0 {
		chunk = 32 << 10
	}
	for len(data) > 0 {
		n := chunk
		if n > len(data) {
			n = len(data)
		}
		if _, err := bw.Write(data[:n]); err != nil {
			return err
		}
		if err := bw.Flush(); err != nil {
			return err
		}
		data = data[n:]
	}
	return nil
}

func max(a, b int64) int64 {
	if a > b {
		return a
	}
	return b
}
