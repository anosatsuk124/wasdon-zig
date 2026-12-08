(module
  (type $rec (func (param v128 i32) (result v128)))
  (table 2 funcref)
  (elem (i32.const 0) $recur $wrong)
  (memory (export "memory") 1)
  (global $seed v128 (v128.const i64x2 0x0102030405060708 0xfedcba9876543210))
  (global $other v128 (v128.const i64x2 0x8888888888888888 0x1111111111111111))
  (global $result (export "result") (mut v128) (v128.const i64x2 0 0))
  (global (export "result_hi") i64 (i64.const 42))
  (global $choice (export "choice") (mut i32) (i32.const 0))
  (global $index (export "index") (mut i32) (i32.const 0))
  (global $sum (export "sum") (mut i32) (i32.const 0))

  (func $recur (type $rec) (param $x v128) (param $n i32) (result v128)
    (local $saved v128)
    local.get $n i32.eqz
    if local.get $x return end
    local.get $x global.get $other v128.xor local.set $saved
    ;; A computed vector below the call, and two locals read after it.
    local.get $x global.get $seed i64x2.add
    local.get $x global.get $other i64x2.add
    local.get $n i32.const 1 i32.sub call $recur
    i64x2.add local.get $saved i64x2.add local.get $x i64x2.add)

  ;; Same scalar word counts as $rec, different Wasm signature.
  (func $wrong (param i64 i64 i32) (result v128) global.get $other)

  (func (export "run")
    (local $arg v128)
    block (result v128)
      loop (result v128)
        global.get $seed global.get $other global.get $choice select (result v128)
        global.get $choice br_if 1
      end
    end
    local.tee $arg
    global.get $choice
    if (result v128) local.get $arg else global.get $seed end
    i64x2.add i32.const 5 global.get $index call_indirect (type $rec)
    global.set $result)

  (func $identity (param v128) (result v128) local.get 0)
  (func $pair (result v128 v128)
    global.get $seed global.get $other call $identity)
  (func (export "pair")
    call $pair global.set $result drop)

  (func (export "shuffle")
    global.get $seed global.get $other
    i8x16.shuffle 24 25 26 27 28 29 30 31 7 6 5 4 3 2 1 0
    global.get $seed
    i8x16.shuffle 8 9 10 11 12 13 14 15 0 1 2 3 4 5 6 7
    global.set $result)

  (func $fresh (param i32) (result v128) (local v128)
    local.get 0 if global.get $seed local.set 1 end local.get 1)
  (func (export "zero")
    i32.const 1 call $fresh drop i32.const 0 call $fresh global.set $result)

  ;; Carry a reference and a vector together over a loop backedge, then
  ;; pass the resulting vector through both forms of tail call.
  (func $forward (type $rec)
    local.get 0 local.get 1 global.get $index return_call_indirect (type $rec))
  (func $tail (type $rec) local.get 0 local.get 1 return_call $forward)
  (func (export "tuple") (local $n i32) (local $v v128)
    ref.null extern global.get $seed
    block (param externref v128) (result externref v128)
      loop $again (param externref v128) (result externref v128)
        global.get $other i64x2.add
        local.get $n i32.const 1 i32.add local.tee $n i32.const 2 i32.lt_u
        br_if $again
      end
    end
    local.set $v ref.is_null
    if local.get $v i32.const 0 call $tail global.set $result end)

  ;; Four blocks of eight signed i16 products, reduced to one i32.
  (func (export "dot") (local $i i32) (local $acc v128)
    loop $next
      local.get $acc
      local.get $i v128.load
      local.get $i v128.load offset=64
      i32x4.dot_i16x8_s i32x4.add local.set $acc
      local.get $i i32.const 16 i32.add local.tee $i i32.const 64 i32.lt_u br_if $next
    end
    local.get $acc i32x4.extract_lane 0 local.get $acc i32x4.extract_lane 1 i32.add
    local.get $acc i32x4.extract_lane 2 i32.add local.get $acc i32x4.extract_lane 3 i32.add
    global.set $sum))
