# Apple Feedback Assistant Report — Metal Shader Compiler Miscompilation on Apple M4

- **Feedback ID:** `FB26066315` (filed 2026-12-21, status: Open)

## Title
**Metal Shader Compiler miscompiles unsigned 32-bit constant division/modulo on `uint(x >> 32u)`: `umulh` reads lower 32-bit half `lo` instead of upper 32-bit half `hi` (Apple M4, macOS 26.5.2)**

## Area / Product
Developer Tools / Metal / Metal Shader Compiler (macOS)

## Environment
- **Hardware:** Apple M4 (arm64)
- **OS:** macOS 26.5.2 (Build `25F84`)
- **Swift / SDK:** Apple Swift 6.3.3 (`swiftlang-6.3.3.1.3 clang-2100.1.1.101`, runtime `MTLDevice.makeLibrary(source:options:)`)
- **Math Mode:** Reproduces under **both** `MTLMathMode.fast` (default) and `MTLMathMode.safe` (`fastMathEnabled = false`)

## Summary
When an unsigned 32-bit integer `hi` is extracted from the upper half of a 64-bit `ulong` via `uint(x >> 32u)` and divided or reduced modulo a **non-power-of-2 compile-time constant** (`hi / C` or `hi % C`), the Metal shader compiler on Apple M4 miscompiles the Granlund–Montgomery magic-multiplier `umulh` lowering:

- The `umulh` instruction reads the **lower 32-bit sub-register `lo` (`uint(x)`)** instead of the **upper 32-bit sub-register `hi` (`uint(x >> 32u)`)**.
- All other uses of `hi` in the same lowering sequence (e.g., `hi - q * C` for `%`, or `((hi - t) >> 1) + t` for add-shift division such as `/ 7u`) still read the **correct upper half `hi`**.
- As a result, `hi % 1000000u` can return values **greater than `3,000,000,000`** (far exceeding the modulus `1,000,000`!).

## Concrete Numeric Proof
For `x = 0xce0e_05fb_1400_3db7UL`:
- `hi = uint(x >> 32u) = 0xce0e_05fb = 3,457,025,531`
- `lo = uint(x)        = 0x1400_3db7 =   335,560,119`

| Expression | Expected | Actual on Apple M4 | Exact Bug Formula |
|---|---|---|---|
| `hi / 1000000u` | `3457` | **`335`** | `lo / 1000000u = 335` |
| `hi % 1000000u` | `25531` | **`3122025531`** | `hi - (lo / 1000000u) * 1000000u = 3457025531 - 335000000` |
| `hi / 1000u` | `3457025` | **`335560`** | `lo / 1000u = 335560` |
| `hi / 7u` | `493860790` | **`438120336`** | `t = mulhi(lo, 0x24924925); (((hi - t) >> 1) + t) >> 2 = 438120336` |

## Scope / Control Tests (What Works Correctly)
The following control cases all produce exact results on the same device and input:
- `as_type<uint2>(x).y / 1000000u` → `3457` (PASS)
- `as_type<uint2>(x).y % 1000000u` → `25531` (PASS)
- `uint(x >> 32u) / dyn_div[0]` (runtime divisor `1000000u`) → `3457` (PASS)
- `uint(x >> 33u) / 1000000u` (shift amount ≠ 32) → `1728` (PASS)
- `int(x >> 32u) / 1000000` (signed division) → `-837` (PASS)
- `mulhi(uint(x >> 32u), 0x431bde83u)` (explicit `mulhi`) → `906238500` (PASS)

This isolates the defect cleanly to the **unsigned `udiv`/`urem` by compile-time constant** lowering / DAG-combine / register-subreg selection pass when the operand is `trunc (lshr i64 %x, 32) to i32`.

## Steps to Reproduce
Save `metal_m4_udiv_shr32_repro.swift` and run:
```bash
swift metal_m4_udiv_shr32_repro.swift
```
The script requires no Xcode project or third-party dependencies, compiles the minimal MSL kernel at runtime with `MTLMathMode.safe`, runs 1 thread on the default Metal device, prints each `FAIL`/`PASS` line, and exits with status `1` when the miscompilation occurs.

## Workaround
Extract the upper 32-bit word with `as_type<uint2>(x).y` instead of `uint(x >> 32u)` before dividing or taking modulo by a compile-time constant (or replace `hi % C` with division-free 64-bit fixed-point scaling where applicable).
