package main

import "wasdon/bindings/udon"

//wasdon:behaviour
type JuliaBehaviour struct {
	Memory      udon.ByteArray `udon:"memory,udonName=__G__memory"`
	Data        udon.ByteArray `udon:"data,export"`
	Side        int32          `udon:"side,export,default=64"`
	Cre         int32          `udon:"cre,export,default=-3277"`
	Cim         int32          `udon:"cim,export,default=639"`
	MaxIter     int32          `udon:"maxIter,export,default=32"`
	RowsPerStep int32          `udon:"rowsPerStep,export,default=8"`
	Finished    int32          `udon:"finished,export,setter"`
}

const maxSide = 256

var (
	pixels  [maxSide * maxSide]byte
	side    int32
	cre     int32
	cim     int32
	maxIter int32
	row     int32
)

func escape(x, y int32) byte {
	zr := ((2*x + 1 - side) * 6144) / side
	zi := ((2*y + 1 - side) * 6144) / side
	var n int32
	for n < maxIter {
		zr2 := (zr * zr) >> 12
		zi2 := (zi * zi) >> 12
		if zr2+zi2 > 16384 {
			break
		}
		zi = ((zr * zi) >> 11) + cim
		zr = zr2 - zi2 + cre
		n++
	}
	return byte(n)
}

func computeRows(count int32) {
	end := row + count
	if end > side {
		end = side
	}
	s := side
	for row < end {
		base := row * s
		for x := int32(0); x < s; x++ {
			pixels[base+x] = escape(x, row)
		}
		row++
	}
	if row >= s {
		SetFinished(1)
	} else {
		SetFinished(0)
	}
}

//export Load
func Load() {
	s := GetSide()
	if s < 1 {
		s = 1
	} else if s > maxSide {
		s = maxSide
	}
	side = s
	cre = GetCre()
	cim = GetCim()
	mi := GetMaxIter()
	if mi < 1 {
		mi = 1
	} else if mi > 255 {
		mi = 255
	}
	maxIter = mi
	row = 0
	SetFinished(0)
}

//export Step
func Step() {
	r := GetRowsPerStep()
	if r < 1 {
		r = 1
	}
	computeRows(r)
}

//export Run
func Run() {
	computeRows(side)
}

//export Read
func Read() {
	target := GetData()
	n := side * side
	if target.IsValid() && target.Get_Length() >= n {
		udon.CopySliceToArray(GetMemory(), pixels[:n], target, 0)
	}
}

func writeDecimal(out []byte, value uint32) {
	v := value
	for i := len(out) - 1; i >= 0; i-- {
		out[i] = byte('0' + v%10)
		v /= 10
	}
}

//export SelfTest
func SelfTest() {
	Load()
	Run()
	hash := uint32(0x811C9DC5)
	n := side * side
	for i := int32(0); i < n; i++ {
		hash = (hash ^ uint32(pixels[i])) * 16777619
	}
	text := [37]byte{
		'j', 'u', 'l', 'i', 'a', ' ',
		'0', '0', '0', 'x', '0', '0', '0', ' ',
		'i', 't', 'e', 'r', '=', '0', '0', '0', ' ',
		'f', 'n', 'v', '=', '0', 'x',
		'0', '0', '0', '0', '0', '0', '0', '0',
	}
	writeDecimal(text[6:9], uint32(side))
	writeDecimal(text[10:13], uint32(side))
	writeDecimal(text[19:22], uint32(maxIter))
	const hex = "0123456789abcdef"
	for i := 0; i < 8; i++ {
		text[29+i] = hex[(hash>>uint(28-4*i))&15]
	}
	udon.Log(udon.StrBytes(text[:]))
}

func main() {}
