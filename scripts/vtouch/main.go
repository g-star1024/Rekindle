// vtouch - create a virtual touchscreen via /dev/uinput and drive it from stdin.
// Protocol (one command per line):
//
//	tap x y            -> full down/up at (x, y)
//	down x y           -> press at (x, y)
//	move x y           -> move current touch to (x, y)
//	up                 -> release
//	swipe x1 y1 x2 y2 ms -> drag from (x1,y1) to (x2,y2) over ms milliseconds
//
// Coordinates default to 1280x720; pass "width height" to match another display.
// Prints OK / ERR per command on stdout.
package main

import (
	"bufio"
	"encoding/binary"
	"fmt"
	"os"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

const (
	devPath = "/dev/uinput"

	uiSetEvBit   = 0x40045564
	uiSetKeyBit  = 0x40045565
	uiSetPropBit = 0x4004556e
	uiSetAbsBit  = 0x40045567
	uiDevCreate  = 0x5501
	uiAbsSetup   = 0x401c5504
	uiDevSetup   = 0x405c5503

	evSyn = 0x00
	evKey = 0x01
	evAbs = 0x03

	synReport = 0

	btnTouch = 0x14a

	absX            = 0x00
	absY            = 0x01
	absMtSlot       = 0x2f
	absMtTouchMajor = 0x30
	absMtPositionX  = 0x35
	absMtPositionY  = 0x36
	absMtPressure   = 0x3a
	absMtTrackingID = 0x39

	inputPropDirect = 0x01
)

var maxX = 1279
var maxY = 719

var fd uintptr
var trackingID int32 = 0

func ioctl(req uint, arg uintptr) error {
	_, _, e := syscall.Syscall(syscall.SYS_IOCTL, fd, uintptr(req), arg)
	if e != 0 {
		return e
	}
	return nil
}

func setBit(req uint, bit int) error {
	return ioctl(req, uintptr(bit))
}

type inputEvent struct {
	sec   int64
	usec  int64
	etype uint16
	code  uint16
	value int32
}

func emit(etype uint16, code uint16, value int32) error {
	now := time.Now()
	ev := inputEvent{
		sec:   now.Unix(),
		usec:  int64(now.Nanosecond() / 1000),
		etype: etype,
		code:  code,
		value: value,
	}
	buf := make([]byte, 24)
	binary.LittleEndian.PutUint64(buf[0:], uint64(ev.sec))
	binary.LittleEndian.PutUint64(buf[8:], uint64(ev.usec))
	binary.LittleEndian.PutUint16(buf[16:], ev.etype)
	binary.LittleEndian.PutUint16(buf[18:], ev.code)
	binary.LittleEndian.PutUint32(buf[20:], uint32(ev.value))
	_, err := syscall.Write(int(fd), buf)
	return err
}

func touchDown(x, y int32) error {
	trackingID++
	seq := []struct {
		t, c uint16
		v    int32
	}{
		{evAbs, absMtSlot, 0},
		{evAbs, absMtTrackingID, trackingID},
		{evAbs, absMtPositionX, x},
		{evAbs, absMtPositionY, y},
		{evAbs, absMtTouchMajor, 5},
		{evAbs, absMtPressure, 50},
		{evKey, btnTouch, 1},
		{evAbs, absX, x},
		{evAbs, absY, y},
		{evSyn, synReport, 0},
	}
	for _, s := range seq {
		if err := emit(s.t, s.c, s.v); err != nil {
			return err
		}
	}
	return nil
}

func touchMove(x, y int32) error {
	if err := emit(evAbs, absMtPositionX, x); err != nil {
		return err
	}
	if err := emit(evAbs, absMtPositionY, y); err != nil {
		return err
	}
	if err := emit(evAbs, absX, x); err != nil {
		return err
	}
	if err := emit(evAbs, absY, y); err != nil {
		return err
	}
	return emit(evSyn, synReport, 0)
}

func touchUp() error {
	if err := emit(evAbs, absMtSlot, 0); err != nil {
		return err
	}
	if err := emit(evAbs, absMtTrackingID, -1); err != nil {
		return err
	}
	if err := emit(evKey, btnTouch, 0); err != nil {
		return err
	}
	return emit(evSyn, synReport, 0)
}

func setup() error {
	fdi, err := syscall.Open(devPath, syscall.O_WRONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return fmt.Errorf("open %s: %v", devPath, err)
	}
	fd = uintptr(fdi)
	for _, b := range []int{evSyn, evKey, evAbs} {
		if err := setBit(uiSetEvBit, b); err != nil {
			return fmt.Errorf("set evbit %d: %v", b, err)
		}
	}
	if err := setBit(uiSetKeyBit, btnTouch); err != nil {
		return err
	}
	for _, b := range []int{absX, absY, absMtSlot, absMtTouchMajor, absMtPositionX, absMtPositionY, absMtPressure, absMtTrackingID} {
		if err := setBit(uiSetAbsBit, b); err != nil {
			return fmt.Errorf("set absbit %d: %v", b, err)
		}
	}
	if err := setBit(uiSetPropBit, inputPropDirect); err != nil {
		return err
	}

	// struct uinput_abs_setup { __u16 code; struct input_absinfo {6 x __s32} }
	absSetup := func(code, min, max int) error {
		b := make([]byte, 28)
		binary.LittleEndian.PutUint16(b[0:], uint16(code))
		binary.LittleEndian.PutUint32(b[4:], uint32(int32(0)))   // value
		binary.LittleEndian.PutUint32(b[8:], uint32(int32(min))) // minimum
		binary.LittleEndian.PutUint32(b[12:], uint32(int32(max)))
		return ioctl(uiAbsSetup, uintptr(unsafe.Pointer(&b[0])))
	}
	if err := absSetup(absX, 0, maxX); err != nil {
		return fmt.Errorf("abs_setup X: %v", err)
	}
	if err := absSetup(absY, 0, maxY); err != nil {
		return fmt.Errorf("abs_setup Y: %v", err)
	}
	if err := absSetup(absMtPositionX, 0, maxX); err != nil {
		return fmt.Errorf("abs_setup MTX: %v", err)
	}
	if err := absSetup(absMtPositionY, 0, maxY); err != nil {
		return fmt.Errorf("abs_setup MTY: %v", err)
	}
	if err := absSetup(absMtSlot, 0, 9); err != nil {
		return fmt.Errorf("abs_setup SLOT: %v", err)
	}
	if err := absSetup(absMtTouchMajor, 0, 255); err != nil {
		return fmt.Errorf("abs_setup TMAJOR: %v", err)
	}
	if err := absSetup(absMtPressure, 0, 255); err != nil {
		return fmt.Errorf("abs_setup PRESSURE: %v", err)
	}
	if err := absSetup(absMtTrackingID, 0, 65535); err != nil {
		return fmt.Errorf("abs_setup TID: %v", err)
	}

	// struct uinput_setup { struct input_id {4 x __u16}; char name[80]; __u32 ff }
	us := make([]byte, 92)
	binary.LittleEndian.PutUint16(us[0:], 0x18)   // BUS_I2C
	binary.LittleEndian.PutUint16(us[2:], 0x2808) // vendor (FocalTech-like)
	binary.LittleEndian.PutUint16(us[4:], 0x0081) // product
	binary.LittleEndian.PutUint16(us[6:], 0x0100) // version
	copy(us[8:], "fts_ts")
	if err := ioctl(uiDevSetup, uintptr(unsafe.Pointer(&us[0]))); err != nil {
		return fmt.Errorf("UI_DEV_SETUP: %v", err)
	}
	if err := ioctl(uiDevCreate, 0); err != nil {
		return fmt.Errorf("UI_DEV_CREATE: %v", err)
	}
	return nil
}

func main() {
	if len(os.Args) >= 3 {
		width, widthErr := strconv.Atoi(os.Args[1])
		height, heightErr := strconv.Atoi(os.Args[2])
		if widthErr != nil || heightErr != nil || width < 1 || height < 1 {
			fmt.Println("usage: vtouch [width height]")
			os.Exit(2)
		}
		maxX = width - 1
		maxY = height - 1
	}
	if err := setup(); err != nil {
		fmt.Println("SETUP ERR:", err)
		os.Exit(1)
	}
	fmt.Println("READY")
	os.Stdout.Sync()
	time.Sleep(500 * time.Millisecond) // let InputReader enumerate

	sc := bufio.NewScanner(os.Stdin)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		f := strings.Fields(line)
		if len(f) == 0 {
			continue
		}
		atoi := func(s string) int32 {
			v, _ := strconv.Atoi(s)
			return int32(v)
		}
		var err error
		switch f[0] {
		case "tap":
			if len(f) != 3 {
				err = fmt.Errorf("bad args")
				break
			}
			err = touchDown(atoi(f[1]), atoi(f[2]))
			time.Sleep(60 * time.Millisecond)
			if e := touchUp(); err == nil {
				err = e
			}
		case "down":
			if len(f) != 3 {
				err = fmt.Errorf("bad args")
				break
			}
			err = touchDown(atoi(f[1]), atoi(f[2]))
		case "move":
			if len(f) != 3 {
				err = fmt.Errorf("bad args")
				break
			}
			err = touchMove(atoi(f[1]), atoi(f[2]))
		case "up":
			err = touchUp()
		case "swipe":
			if len(f) != 6 {
				err = fmt.Errorf("bad args")
				break
			}
			x1, y1, x2, y2 := atoi(f[1]), atoi(f[2]), atoi(f[3]), atoi(f[4])
			ms, _ := strconv.Atoi(f[5])
			if ms < 50 {
				ms = 50
			}
			steps := ms / 20
			err = touchDown(x1, y1)
			for i := 1; i <= steps && err == nil; i++ {
				time.Sleep(20 * time.Millisecond)
				x := x1 + int32(int64(x2-x1)*int64(i)/int64(steps))
				y := y1 + int32(int64(y2-y1)*int64(i)/int64(steps))
				err = touchMove(x, y)
			}
			if e := touchUp(); err == nil {
				err = e
			}
		default:
			err = fmt.Errorf("unknown cmd")
		}
		if err != nil {
			fmt.Println("ERR", line, err)
		} else {
			fmt.Println("OK", line)
		}
		os.Stdout.Sync()
	}
}
