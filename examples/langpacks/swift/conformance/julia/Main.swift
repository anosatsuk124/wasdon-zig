// Wasdon Swift Julia-set Conformance & Benchmark Program.
// Implements the cross-language Q12 fixed-point integer Julia kernel.

nonisolated(unsafe) var pixels = InlineArray<65536, UInt8>(repeating: 0)
nonisolated(unsafe) var gSide: Int32 = 0
nonisolated(unsafe) var gCre: Int32 = 0
nonisolated(unsafe) var gCim: Int32 = 0
nonisolated(unsafe) var gMaxIter: Int32 = 0
nonisolated(unsafe) var gRow: Int32 = 0

@inline(__always)
func clamp(_ v: Int32, _ lo: Int32, _ hi: Int32) -> Int32 {
    if v < lo { return lo }
    if v > hi { return hi }
    return v
}

/// Iterations before |z| exceeds 2, in Q12 fixed point (4096 = 1.0).
@inline(__always)
func escape(_ x: Int32, _ y: Int32, _ side: Int32, _ cre: Int32, _ cim: Int32, _ maxIter: Int32) -> UInt8 {
    var zr = ((x &<< 1) &+ 1 &- side) &* 6144 / side
    var zi = ((y &<< 1) &+ 1 &- side) &* 6144 / side
    var n: Int32 = 0
    while n < maxIter {
        let zr2 = (zr &* zr) &>> 12
        let zi2 = (zi &* zi) &>> 12
        if (zr2 &+ zi2) > 16384 {
            break
        }
        zi = ((zr &* zi) &>> 11) &+ cim
        zr = (zr2 &- zi2) &+ cre
        n &+= 1
    }
    return UInt8(truncatingIfNeeded: n)
}

func computeRows(_ count: Int32) {
    let side = gSide
    let cre = gCre
    let cim = gCim
    let maxIter = gMaxIter
    var row = gRow
    let targetEnd = row &+ count
    let end = targetEnd < side ? targetEnd : side

    withUnsafeMutablePointer(to: &pixels) { rawPtr in
        let base = UnsafeMutableRawPointer(rawPtr).assumingMemoryBound(to: UInt8.self)
        while row < end {
            let rowOffset = Int(row &* side)
            var x: Int32 = 0
            while x < side {
                base[rowOffset &+ Int(x)] = escape(x, row, side, cre, cim, maxIter)
                x &+= 1
            }
            row &+= 1
        }
    }
    gRow = row
    Fields.finished = row >= side ? 1 : 0
}

@_expose(wasm, "Load")
@_cdecl("Load")
public func Load() {
    gSide = clamp(Fields.side, 1, 256)
    gCre = Fields.cre
    gCim = Fields.cim
    gMaxIter = clamp(Fields.maxIter, 1, 255)
    gRow = 0
    Fields.finished = 0
}

@_expose(wasm, "Step")
@_cdecl("Step")
public func Step() {
    let r = Fields.rowsPerStep
    computeRows(r > 1 ? r : 1)
}

@_expose(wasm, "Run")
@_cdecl("Run")
public func Run() {
    computeRows(gSide)
}

@_expose(wasm, "Read")
@_cdecl("Read")
public func Read() {
    let target = Fields.data
    let n = gSide &* gSide
    if target.isValid && target.get_Length() >= n {
        withUnsafePointer(to: &pixels) { ptr in
            Udon.copyToArray(memory: Fields.memory, from: ptr, count: n, into: target, offset: 0)
        }
    }
}

@inline(__always)
func writeDecimal3(_ buf: UnsafeMutablePointer<UInt8>, _ offset: Int, _ value: UInt32) {
    var v = value
    buf[offset + 2] = 48 &+ UInt8(truncatingIfNeeded: v % 10)
    v /= 10
    buf[offset + 1] = 48 &+ UInt8(truncatingIfNeeded: v % 10)
    v /= 10
    buf[offset] = 48 &+ UInt8(truncatingIfNeeded: v % 10)
}

@inline(__always)
func hexDigit(_ nibble: UInt32) -> UInt8 {
    let n = UInt8(truncatingIfNeeded: nibble & 15)
    return n < 10 ? (48 &+ n) : (87 &+ n) // '0'..'9', 'a'..'f'
}

@_expose(wasm, "SelfTest")
@_cdecl("SelfTest")
public func SelfTest() {
    Load()
    Run()
    let total = Int(gSide &* gSide)
    var hash: UInt32 = 0x811C9DC5
    withUnsafePointer(to: &pixels) { rawPtr in
        let base = UnsafeRawPointer(rawPtr).assumingMemoryBound(to: UInt8.self)
        var i = 0
        while i < total {
            hash = (hash ^ UInt32(base[i])) &* 16777619
            i &+= 1
        }
    }

    // "julia SSSxSSS iter=III fnv=0xHHHHHHHH" (37 bytes)
    var text = InlineArray<37, UInt8>(repeating: 32)
    withUnsafeMutablePointer(to: &text) { rawPtr in
        let p = UnsafeMutableRawPointer(rawPtr).assumingMemoryBound(to: UInt8.self)
        // "julia "
        p[0] = 106; p[1] = 117; p[2] = 108; p[3] = 105; p[4] = 97; p[5] = 32
        writeDecimal3(p, 6, UInt32(bitPattern: gSide))
        p[9] = 120 // 'x'
        writeDecimal3(p, 10, UInt32(bitPattern: gSide))
        // " iter="
        p[13] = 32; p[14] = 105; p[15] = 116; p[16] = 101; p[17] = 114; p[18] = 61
        writeDecimal3(p, 19, UInt32(bitPattern: gMaxIter))
        // " fnv=0x"
        p[22] = 32; p[23] = 102; p[24] = 110; p[25] = 118; p[26] = 61; p[27] = 48; p[28] = 120
        var j = 0
        while j < 8 {
            p[29 &+ j] = hexDigit(hash >> UInt32(28 &- 4 &* j))
            j &+= 1
        }
        Udon.log(Udon.str(p, count: 37))
    }
}
