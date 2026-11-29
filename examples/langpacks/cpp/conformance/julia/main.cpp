#include "wasdon.hpp"
using namespace wasdon;

#define FIELDS(X) \
    X(RO, ByteArray, memory, SystemByteArray, WD_NAME(__G__memory)) \
    X(RO, ByteArray, data, SystemByteArray, WD_EXPORT) \
    X(RO, int, side, int, WD_EXPORT WD_DEFAULT(64)) \
    X(RO, int, cre, int, WD_EXPORT WD_DEFAULT(-3277)) \
    X(RO, int, cim, int, WD_EXPORT WD_DEFAULT(639)) \
    X(RO, int, maxIter, int, WD_EXPORT WD_DEFAULT(32)) \
    X(RO, int, rowsPerStep, int, WD_EXPORT WD_DEFAULT(8)) \
    X(RW, int, finished, int, WD_EXPORT)
#define EVENTS(X) X(load, Load) X(step, Step) X(run, Run) X(readPixels, Read) X(selfTest, SelfTest)
WD_BEHAVIOUR(none, FIELDS, EVENTS)

static unsigned char pixels[256*256];
static int side, cre, cim, maxIter, row;
static int clamp(int v, int low, int high) { return v < low ? low : v > high ? high : v; }

static int escape(int x, int y) {
    int zr = (2*x+1-side)*6144/side;
    int zi = (2*y+1-side)*6144/side;
    int n = 0;
    for (; n < maxIter; ++n) {
        int zr2 = zr*zr >> 12, zi2 = zi*zi >> 12;
        if (zr2+zi2 > 16384) break;
        zi = (zr*zi >> 11) + cim;
        zr = zr2-zi2 + cre;
    }
    return n;
}
static void rows(int count) {
    int end = row + clamp(count, 0, side-row);
    for (; row < end; ++row)
        for (int x = 0; x < side; ++x)
            pixels[row*side+x] = escape(x,row);
    field::set_finished(row >= side);
}
void load() {
    side = clamp(field::side(),1,256);
    cre = field::cre();
    cim = field::cim();
    maxIter = clamp(field::maxIter(),1,255);
    row = 0;
    field::set_finished(0);
}
void step() { rows(clamp(field::rowsPerStep(),1,256)); }
void run() { rows(side); }
void readPixels() {
    auto dst = field::data();
    if (dst.isValid() && dst.get_Length() >= side*side)
        copyToArray(field::memory(), pixels, side*side, dst);
}
static void decimal(char* dst, unsigned n) {
    for (int i = 2; i >= 0; --i) {
        dst[i] = '0' + n%10;
        n /= 10;
    }
}
void selfTest() {
    load();
    run();
    unsigned hash = 0x811c9dc5;
    for (int i = 0; i < side*side; ++i) hash = (hash ^ pixels[i]) * 16777619u;
    char text[] = "julia 000x000 iter=000 fnv=0x00000000";
    decimal(text+6, side);
    decimal(text+10, side);
    decimal(text+19, maxIter);
    for (int i = 0; i < 8; ++i) text[29+i] = "0123456789abcdef"[(hash >> (28-4*i)) & 15];
    log(str(text));
}
