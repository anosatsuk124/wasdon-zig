declare name "wasdon_julia_dsp";
declare description "Stateful Q12 fixed-point Julia-set iterator written in Faust";

// Exact integer truncating division (Faust's `/` is floating-point).
truncDiv = ffunction(int udonTruncDiv(int, int), "udon_faust.h", "");

cre  = int(nentry("cre",  -3277, -32768, 32767, 1));
cim  = int(nentry("cim",    639, -32768, 32767, 1));
side = int(nentry("side",    64,      1,   256, 1));

coord(idx) = truncDiv((2 * idx + 1 - side) * 6144, side);

// Stateful Q12 Julia-set step using Faust's recursive operator (~):
//   reset == 1: initializes (zr, zi) from pixel (x, y) and evaluates iteration 0
//   reset == 0: advances (zr, zi) in pure int32 state and outputs escaped (0 or 1)
julia_iter(reset, x, y) = (step ~ (_, _)) : (!, !, _)
with {
    step(zr_prev, zi_prev) = zr_next, zi_next, escaped
    with {
        zr = select2(reset, zr_prev, coord(x));
        zi = select2(reset, zi_prev, coord(y));
        zr2 = (zr * zr) >> 12;
        zi2 = (zi * zi) >> 12;
        escaped = (zr2 + zi2) > 16384;
        zr_next = zr2 - zi2 + cre;
        zi_next = ((zr * zi) >> 11) + cim;
    };
};

process(reset, x, y) = julia_iter(int(reset), int(x), int(y));
