#![no_std]
mod bindings;
use bindings::*;

#[derive(Clone, Copy)]
struct Kernel {
    side: i32,
    cre: i32,
    cim: i32,
    iter: i32,
    row: i32,
}
static mut K: Kernel = Kernel {
    side: 0,
    cre: 0,
    cim: 0,
    iter: 0,
    row: 0,
};
static mut PIXELS: [u8; 256 * 256] = [0; 256 * 256];

impl Kernel {
    fn escape(self, x: i32, y: i32) -> u8 {
        let coord = |v| ((2 * v + 1 - self.side) * 6144) / self.side;
        let (mut zr, mut zi) = (coord(x), coord(y));
        let mut n = 0;
        while n < self.iter {
            let zr2 = (zr * zr) >> 12;
            let zi2 = (zi * zi) >> 12;
            if zr2 + zi2 > 16384 {
                break;
            }
            zi = ((zr * zi) >> 11) + self.cim;
            zr = zr2 - zi2 + self.cre;
            n += 1;
        }
        n as u8
    }
}

fn rows(count: i32) {
    let k = unsafe { K };
    let end = k.row.saturating_add(count).min(k.side);
    for y in k.row..end {
        for x in 0..k.side {
            unsafe { PIXELS[(y * k.side + x) as usize] = k.escape(x, y) }
        }
    }
    unsafe { K.row = end }
    finished::set((end >= k.side) as i32);
}

fn decimal(out: &mut [u8], mut n: i32) {
    for digit in out.iter_mut().rev() {
        *digit = b'0' + (n % 10) as u8;
        n /= 10;
    }
}

behaviour! {
    sync "none";
    fields {
        memory: SystemByteArray [udonName="__G__memory"];
        data: SystemByteArray [export=true];
        side: i32 [export=true, default=64];
        cre: i32 [export=true, default=-3277];
        cim: i32 [export=true, default=639];
        maxIter: i32 [export=true, default=32];
        rowsPerStep: i32 [export=true, default=8];
        finished: i32 => set_finished [export=true];
    }
    events {
        fn Load() {
            unsafe { K = Kernel { side: side::get().clamp(1,256), cre: cre::get(), cim: cim::get(),
                                  iter: maxIter::get().clamp(1,255), row: 0 } }
            finished::set(0);
        }
        fn Step() { rows(rowsPerStep::get().max(1)) }
        fn Run() { rows(unsafe { K.side }) }
        fn Read() {
            let dest = data::get();
            let n = unsafe { K.side * K.side };
            if Handle::is_valid(dest) && dest.get_Length() >= n {
                copy_to_array(memory::get(), unsafe { &PIXELS[..n as usize] }, dest, 0);
            }
        }
        fn SelfTest() {
            Load();
            Run();
            let k = unsafe { K };
            let mut hash = 0x811c9dc5u32;
            for &p in unsafe { &PIXELS[..(k.side * k.side) as usize] } {
                hash = (hash ^ p as u32).wrapping_mul(16777619);
            }
            let mut msg = *b"julia 000x000 iter=000 fnv=0x00000000";
            decimal(&mut msg[6..9],k.side);
            decimal(&mut msg[10..13],k.side);
            decimal(&mut msg[19..22],k.iter);
            for (i,digit) in msg[29..].iter_mut().enumerate() {
                *digit = b"0123456789abcdef"[((hash >> (28 - 4*i)) & 15) as usize];
            }
            log(unsafe { core::str::from_utf8_unchecked(&msg) });
        }
    }
}
