# Conformance

```sh
wasdon language conformance . --case release-age --case bindings --json
wasdon language conformance . --coverage all --json
```

The expectations are built into the CLI. A pack passes when every case
passes. The JSON report names each case and includes an error for failures.
`wasdon language validate .` first checks toolchain readiness. Resolve a
missing pin or target with `wasdon language setup .`. The cases are release-age,
bindings, template, the enabled switch test, and abi/julia when their directories exist.

| case | what it builds | passes when |
|---|---|---|
| `release-age` | loads the manifest and inspects each tool pin | each `released` date is at least seven days old, or the tool's `security` URL identifies the vulnerability this release fixes. Future dates fail. |
| `bindings` | renders `templates/bindings/`, copies `library/`, runs optional binding steps, renders `bindings.describe` | output is nonempty and every catalog extern has a nonempty declaration |
| `template` | `template/` | it builds, translates, checks, and running the manifest's `test.events` logs every `test.logs` line |
| `switch` | `template/` | the two-VM shared-switch scenario passes (below). Full conformance reports this case as skipped when `test.switch = false`. |
| `abi` | `conformance/abi/` | running `_start,_interact,_interact,Ping` logs exactly the 14 lines below, nothing else |
| `julia` | `conformance/julia/` | `SelfTest` logs the checksum line; `Load`, `Step`, `Run`, `Read`, `SelfTest` are exported and run without a fault |
| `coverage` | probe templates rendered in staged starters | every sampled extern appears in the assembly. With `--coverage all`, the case's `externs` equals `of`. Zero skips the case. |

Each project is staged like `wasdon init` does: a copy with fresh
`bindings/` and `wasdon.json`. Use the given `wasdon.meta.json` files, or
generate metadata with identical fields from your library and delete the
file: when both exist, the file wins (it is passed with `--meta` and the
embedded `__udon_meta` is ignored).

Reference implementations written against the bare ABI, in Zig, are in
[`assets/reference/`](../assets/reference/): `starter.zig`, `abi.zig`,
`julia.zig` with their metadata, plus `expected.json` with the exact event
sequences and logs. First port the bare ABI program by hand and pass
`wasdon language conformance . --case abi`. Once the wrappers and library
exist, exercise them in all three programs and rerun the same tests.

## Starter (`template/`)

Fields (given in `template/wasdon.meta.json`): `gameObject` (GameObject,
this), `behaviour` (UdonBehaviour, this), `target` (GameObject, exported),
`switchOn` (bool, exported, synced, setter `set_switchOn`),
`onPlayerJoinedPlayer` (VRCPlayerApi). `behaviour.syncMode` is `manual`.

```
apply():        if target is valid: target.SetActive(switchOn)
_start:         log "Hello from Wasdon"; apply()
_interact:      Networking.SetOwner(Networking.LocalPlayer, gameObject)
                if Networking.IsOwner(gameObject): switchOn = !switchOn; apply(); behaviour.RequestSerialization()
_onDeserialization: apply()
_onPlayerJoined: if onPlayerJoinedPlayer is valid: log its displayName
```

Switch scenario: VM A (owner) runs `_start`, `_interact`, serializes;
VM B (late joiner, not owner) runs `_start`, receives `switchOn` and runs
`_onDeserialization`; B interacts (takes ownership) and A receives it.
`target` must follow `switchOn` on both.

## ABI program (`conformance/abi/`)

Fields: `count` (int, default 3, setter `set_count`), `switchOn` (bool,
synced, setter `set_switchOn`), `behaviour` (UdonBehaviour, this).
Events and required output (`[info]` is how the emulator prints `Debug.Log`):

```
_start:
  log "Hello from Wasdon"
  sum 1..100 in your language            -> log "sum=" + Int32.ToString(5050)
  fib(20) recursively in your language   -> log "fib(20)=6765"
  q = Math.DivRem(31, 4, out r) via a cell -> log "divrem=7,3"
  Mathf.RoundToInt(Mathf.Sqrt(1764f))    -> log "sqrt=42"
  String.Length of "hello"               -> log "len=5"
  String.IsNullOrEmpty("") as 0/1        -> log "empty=1"
  Int64.ToString(1 << 40)                -> log "i64=1099511627776"
  Convert.ToInt32(Math.Sqrt(2.0) * 1e6)  -> log "f64=1414214"
  read field count                       -> log "count=3"
_interact (runs twice):
  switchOn = !switchOn; count = count + 1
  log "switch=" + switchOn as 0/1 + " count=" + count     -> "switch=1 count=4", then "switch=0 count=5"
Ping:
  log "ping"; behaviour.SendCustomEvent("Pong")
Pong:
  log "pong"
```

Expected log, exactly and in this order:

```
[info] Hello from Wasdon
[info] sum=5050
[info] fib(20)=6765
[info] divrem=7,3
[info] sqrt=42
[info] len=5
[info] empty=1
[info] i64=1099511627776
[info] f64=1414214
[info] count=3
[info] switch=1 count=4
[info] switch=0 count=5
[info] ping
[info] pong
```

Format numbers with the Udon `ToString` members (one EXTERN each) and join
with `SystemString.Concat`; it is both the cheapest and the test of your
handle-returning calls.

## Julia program (`conformance/julia/`) — the cross-language benchmark

The same integer kernel in every language, so pixels are bit-identical and
instruction counts compare languages and compilers. The Unity language
gallery drives exactly this interface from UdonSharp.

Fields (given): `memory` (`__G__memory`, byte[]), `data` (byte[], exported),
`side` (int, 64), `cre` (int, -3277), `cim` (int, 639), `maxIter` (int, 32),
`rowsPerStep` (int, 8), `finished` (int, setter `set_finished`).

State in linear memory: `pixels[256*256]` bytes and the ints `side, cre,
cim, maxIter, row`.

```
escape(x, y):                       // Q12 fixed point: 4096 = 1.0; all i32
  zr = trunc_div((2*x + 1 - side) * 6144, side)     // division truncates toward zero
  zi = trunc_div((2*y + 1 - side) * 6144, side)
  n = 0
  while n < maxIter:
    zr2 = (zr*zr) >> 12             // arithmetic shift
    zi2 = (zi*zi) >> 12
    if zr2 + zi2 > 16384: break
    zi = ((zr*zi) >> 11) + cim
    zr = zr2 - zi2 + cre
    n += 1
  return n                          // stored as one byte

rows(count): end = min(row + count, side)
             for row < end: for x in 0..side-1: pixels[row*side + x] = escape(x, row); row += 1
             finished = (row >= side) ? 1 : 0
Load:     side = clamp(field side, 1, 256); cre, cim = fields; maxIter = clamp(field, 1, 255); row = 0; finished = 0
Step:     rows(max(1, field rowsPerStep))
Run:      rows(side)
Read:     if data is valid and data.Length >= side*side:
             Buffer.BlockCopy(memory, address of pixels, data, 0, side*side)
SelfTest: Load; Run; h = 0x811C9DC5; for each of the side*side pixels p: h = (h xor p) * 16777619 (mod 2^32)
          log "julia SSSxSSS iter=III fnv=0xHHHHHHHH"   (S, I zero-padded decimal, H lower-case hex)
```

No overflow happens in `i32` for these bounds; languages that trap on
overflow (Swift) still need no wrapping operators in `escape`, but the hash
does (`&*`, `wrapping_mul`, unsigned arithmetic).

Expected output: `[info] julia 064x064 iter=032 fnv=0xb24c8a2f`.

Report `stats.SelfTest.instructions` from the JSON: the reference in Zig
(`-OReleaseSmall`) executes 2,782,187 Udon instructions (639,576 EXTERNs).
Close to that is good; much more usually means the compiler kept values in
memory (shadow stack) instead of locals, used 64-bit arithmetic, or called
runtime helpers — look at `wasdon run … --profile`.

## Debugging a failing case

- The report's `error` holds the compiler or translator output.
- Reproduce by hand: `wasdon init /tmp/t --lang <id>` (after `wasdon language
  add .` in a scratch registry) or copy the staged project, then
  `wasdon build /tmp/t --json`, `wasdon inspect <wasm>`, `wasdon run <uasm>
  --events … --profile`.
- `Events not exported`: the export name or signature is wrong (must be
  `() -> ()`), or the linker dropped it.
- A metadata field reports a missing import when neither its getter nor a
  declared setter survives with the specified module/name. Use or retain the
  accessor in the native source and inspect the final module's imports.
- A fault inside an extern: wrong argument order or type, a handle created
  from an integer, or a missing receiver.
