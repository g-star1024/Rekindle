// hostbench: W11 host 侧验证接收器（独立于 Swift App，先做通道/帧率取证）
// 监听端口，收 agent 的 banner + 脏 tile 帧，重组完整帧缓冲，统计 fps/吞吐。
// 用法: go run ./hostbench -port 18999 [-dump /tmp/frame.raw]
package main

import (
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
	port     = flag.Int("port", 18999, "监听端口")
	unixPath = flag.String("unix", "", "连接 QEMU Unix socket（设置后不监听 TCP）")
	dump     = flag.String("dump", "", "收到第 N 帧后落盘最新完整帧（raw BGRA）路径")
)

func readFull(r io.Reader, buf []byte) error {
	_, err := io.ReadFull(r, buf)
	return err
}

func main() {
	flag.Parse()
	if *unixPath != "" {
		for {
			c, err := net.Dial("unix", *unixPath)
			if err != nil {
				time.Sleep(200 * time.Millisecond)
				continue
			}
			fmt.Fprintf(os.Stderr, "[bench] Unix 连接 %s\n", *unixPath)
			handle(c)
			return
		}
	}
	ln, err := net.Listen("tcp", fmt.Sprintf(":%d", *port))
	if err != nil {
		fmt.Fprintf(os.Stderr, "listen: %v\n", err)
		os.Exit(1)
	}
	fmt.Fprintf(os.Stderr, "[bench] 监听 :%d\n", *port)

	for {
		c, err := ln.Accept()
		if err != nil {
			continue
		}
		fmt.Fprintf(os.Stderr, "[bench] 连接来自 %s\n", c.RemoteAddr())
		handle(c)
	}
}

func handle(c net.Conn) {
	defer c.Close()

	hdr := make([]byte, 32)
	if err := readFull(c, hdr); err != nil {
		fmt.Fprintf(os.Stderr, "[bench] banner: %v\n", err)
		return
	}
	if string(hdr[:4]) != "RKFB" {
		fmt.Fprintf(os.Stderr, "[bench] 魔数错误: %q\n", hdr[:4])
		return
	}
	w := int(binary.LittleEndian.Uint32(hdr[8:]))
	compressedFrames := binary.LittleEndian.Uint32(hdr[4:]) >= 2
	wholeFrameCompressed := binary.LittleEndian.Uint32(hdr[4:]) >= 3
	h := int(binary.LittleEndian.Uint32(hdr[12:]))
	bpp := int(binary.LittleEndian.Uint32(hdr[16:]))
	tile := int(binary.LittleEndian.Uint32(hdr[20:]))
	tilesX := int(binary.LittleEndian.Uint32(hdr[24:]))
	tilesY := int(binary.LittleEndian.Uint32(hdr[28:]))
	fmt.Fprintf(os.Stderr, "[bench] banner: %dx%d bpp=%d tile=%d %dx%d\n", w, h, bpp, tile, tilesX, tilesY)

	pxBytes := bpp / 8
	stride := w * pxBytes
	framebuf := make([]byte, stride*h)
	fh := make([]byte, 8)
	ti := make([]byte, 4)

	var frames, bytesIn int64
	var lastSeq uint32
	var gaps int64
	start := time.Now()
	dumped := false

	for {
		if err := readFull(c, fh); err != nil {
			// Static KMS scenes intentionally send only one full frame. Emit the
			// pending sample on EOF so a probe does not look like it received only
			// the banner when no second frame arrives to trigger the 5s ticker.
			if frames > 0 {
				el := time.Since(start)
				fmt.Fprintf(os.Stderr, "[bench] final: 收帧 %.1f fps, %.2f MB/s, 累计帧 %d, 乱序/缺口 %d\n",
					float64(frames)/el.Seconds(), float64(bytesIn)/el.Seconds()/1048576, frames, gaps)
			}
			fmt.Fprintf(os.Stderr, "[bench] 帧头: %v\n", err)
			return
		}
		seq := binary.LittleEndian.Uint32(fh[0:])
		dirty := int(binary.LittleEndian.Uint32(fh[4:]))
		if frames > 0 && seq != lastSeq+1 {
			gaps++
		}
		lastSeq = seq
		bytesIn += 8
		if wholeFrameCompressed && dirty == tilesX*tilesY {
			var lenBuf [4]byte
			if err := readFull(c, lenBuf[:]); err != nil {
				fmt.Fprintf(os.Stderr, "[bench] full-frame 长度: %v\n", err)
				return
			}
			compressedLen := int(binary.LittleEndian.Uint32(lenBuf[:]))
			if compressedLen <= 0 || compressedLen > len(framebuf)*2+1024 {
				fmt.Fprintf(os.Stderr, "[bench] full-frame 长度非法: %d\n", compressedLen)
				return
			}
			compressed := make([]byte, compressedLen)
			if err := readFull(c, compressed); err != nil {
				fmt.Fprintf(os.Stderr, "[bench] full-frame 数据: %v\n", err)
				return
			}
			zr, err := zlib.NewReader(bytes.NewReader(compressed))
			if err != nil {
				fmt.Fprintf(os.Stderr, "[bench] full-frame zlib: %v\n", err)
				return
			}
			if _, err = io.ReadFull(zr, framebuf); err == nil {
				err = zr.Close()
			} else {
				_ = zr.Close()
			}
			if err != nil {
				fmt.Fprintf(os.Stderr, "[bench] full-frame 解压: %v\n", err)
				return
			}
			bytesIn += int64(4 + compressedLen)
			frames++
			if el := time.Since(start); el >= 5*time.Second {
				fmt.Fprintf(os.Stderr, "[bench] stat: 收帧 %.1f fps, %.2f MB/s, 累计帧 %d, 乱序/缺口 %d\n",
					float64(frames)/el.Seconds(), float64(bytesIn)/el.Seconds()/1048576, frames, gaps)
				frames, bytesIn, gaps = 0, 0, 0
				start = time.Now()
			}
			continue
		}

		for d := 0; d < dirty; d++ {
			if err := readFull(c, ti); err != nil {
				fmt.Fprintf(os.Stderr, "[bench] tile 头: %v\n", err)
				return
			}
			rawTile := binary.LittleEndian.Uint32(ti)
			compressedTile := compressedFrames && (rawTile&0x80000000) != 0
			t := int(rawTile &^ 0x80000000)
			tx, ty := t%tilesX, t/tilesX
			x0, y0 := tx*tile, ty*tile
			x1, y1 := x0+tile, y0+tile
			if x1 > w {
				x1 = w
			}
			if y1 > h {
				y1 = h
			}
			rowBytes := (x1 - x0) * pxBytes
			payloadBytes := (y1 - y0) * rowBytes
			if compressedTile {
				var lenBuf [4]byte
				if err := readFull(c, lenBuf[:]); err != nil {
					fmt.Fprintf(os.Stderr, "[bench] compressed tile 长度: %v\n", err)
					return
				}
				compressedLen := int(binary.LittleEndian.Uint32(lenBuf[:]))
				if compressedLen <= 0 || compressedLen > payloadBytes*2+1024 {
					fmt.Fprintf(os.Stderr, "[bench] compressed tile 长度非法: %d\n", compressedLen)
					return
				}
				compressed := make([]byte, compressedLen)
				if err := readFull(c, compressed); err != nil {
					fmt.Fprintf(os.Stderr, "[bench] compressed tile 数据: %v\n", err)
					return
				}
				zr, err := zlib.NewReader(bytes.NewReader(compressed))
				if err != nil {
					fmt.Fprintf(os.Stderr, "[bench] zlib: %v\n", err)
					return
				}
				decoded := make([]byte, payloadBytes)
				if _, err = io.ReadFull(zr, decoded); err == nil {
					err = zr.Close()
				} else {
					_ = zr.Close()
				}
				if err != nil {
					fmt.Fprintf(os.Stderr, "[bench] zlib 解码: %v\n", err)
					return
				}
				for row := 0; row < y1-y0; row++ {
					off := (y0+row)*stride + x0*pxBytes
					copy(framebuf[off:off+rowBytes], decoded[row*rowBytes:(row+1)*rowBytes])
				}
				bytesIn += int64(8 + compressedLen)
			} else {
				for y := y0; y < y1; y++ {
					off := y*stride + x0*pxBytes
					end := off + rowBytes
					if err := readFull(c, framebuf[off:end]); err != nil {
						fmt.Fprintf(os.Stderr, "[bench] tile 数据: %v\n", err)
						return
					}
				}
				bytesIn += int64(4 + payloadBytes)
			}
		}
		frames++

		if *dump != "" && frames == 60 && !dumped {
			if err := os.WriteFile(*dump, framebuf, 0644); err == nil {
				fmt.Fprintf(os.Stderr, "[bench] 第 60 帧已落盘 %s（%d 字节）\n", *dump, len(framebuf))
			}
			dumped = true
		}

		if el := time.Since(start); el >= 5*time.Second {
			fmt.Fprintf(os.Stderr, "[bench] stat: 收帧 %.1f fps, %.2f MB/s, 累计帧 %d, 乱序/缺口 %d\n",
				float64(frames)/el.Seconds(), float64(bytesIn)/el.Seconds()/1048576, frames, gaps)
			frames, bytesIn, gaps = 0, 0, 0
			start = time.Now()
		}
	}
}
