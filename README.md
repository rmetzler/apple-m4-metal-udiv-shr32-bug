# Apple M4 Metal Shader Compiler Bug: `uint(x >> 32u) / C` and `% C`

Minimal standalone reproducer for a Metal Shader Compiler (AGX backend) code-generation bug observed on **Apple M4** (`macOS 26.5.2`, Build `25F84`), reproducing under **both** `MTLMathMode.fast` and `MTLMathMode.safe`.

> **Apple Feedback Assistant ID:** `FB26066315` (filed 2026-12-21, status: Open)  
> See [`APPLE_FEEDBACK_REPORT.md`](APPLE_FEEDBACK_REPORT.md) for the full report text.

## Summary

When an unsigned 32-bit integer `hi` is extracted from the upper half of a 64-bit `ulong` via `uint(x >> 32u)` and divided or reduced modulo a **non-power-of-2 compile-time constant** (`hi / C` or `hi % C`), the Metal shader compiler miscompiles the Granlund–Montgomery `umulh` lowering:

- The `umulh` instruction reads the **lower 32-bit sub-register `lo` (`uint(x)`)** instead of `hi` (`uint(x >> 32u)`).
- Remaining instructions in the same lowering (`hi - q * C` for `%`, or `((hi - t) >> 1) + t` for add-shift division such as `/ 7u`) still read the **correct upper half `hi`**.
- As a result, `hi % 1000000u` can return **`3,122,025,531`** — over 3,000× larger than the modulus `1,000,000`!

## Quick Run (No Xcode Project Required)

```bash
swift metal_m4_udiv_shr32_repro.swift
```

Exits with status `0` if Metal produces exact results, or `1` if the miscompilation is reproduced.

### Observed Output on Apple M4 (`macOS 26.5.2`, Build `25F84`)

```text
Metal device: Apple M4
Input x = 0xce0e05fb14003db7 (hi = 0xce0e05fb = 3457025531, lo = 0x14003db7 = 335560119)
Compile options: MTLMathMode.safe

[PASS] hi = uint(x >> 32u)                        got=3457025531  expected=3457025531
[FAIL] hi / 1000000u                              got=       335  expected=      3457
[FAIL] hi % 1000000u                              got=3122025531  expected=     25531
[FAIL] hi / 1000u                                 got=    335560  expected=   3457025
[FAIL] hi / 7u                                    got= 438120336  expected= 493860790
[PASS] as_type<uint2>(x).y / 1000000u [control]   got=      3457  expected=      3457
[PASS] as_type<uint2>(x).y % 1000000u [control]   got=     25531  expected=     25531
[PASS] hi / dyn_div[0]                [control]   got=      3457  expected=      3457
[PASS] uint(x >> 33u) / 1000000u      [control]   got=      1728  expected=      1728
[PASS] mulhi(hi, 0x431bde83u)         [control]   got= 906238500  expected= 906238500

Confirmed AGX umulh sub-register mismatch on hi / 7u:
  (((hi - mulhi(lo, 0x24924925)) >> 1) + mulhi(lo, 0x24924925)) >> 2 == 438120336
```

## Exact Bug Formula Breakdown

For `x = 0xce0e_05fb_1400_3db7UL` (`hi = 3,457,025,531`, `lo = 335,560,119`):

| MSL Expression | Expected | Actual on Apple M4 | Exact Formula Executed |
|---|---:|---:|---|
| `hi / 1000000u` | `3457` | **`335`** | `lo / 1000000u = 335` |
| `hi % 1000000u` | `25531` | **`3122025531`** | `hi - (lo / 1000000u) * 1000000u` |
| `hi / 1000u` | `3457025` | **`335560`** | `lo / 1000u = 335560` |
| `hi / 7u` | `493860790` | **`438120336`** | `t = mulhi(lo, 0x24924925); (((hi - t) >> 1) + t) >> 2` |

## Workaround

Extract the upper 32-bit half via `as_type<uint2>(x).y` instead of `uint(x >> 32u)` before dividing or taking modulo by a compile-time constant:

```metal
uint hi = as_type<uint2>(x).y;
uint q  = hi / 1000000u; // exact
uint r  = hi % 1000000u; // exact
```

(Or, for PRNG scaling such as `u32 -> [0, C)`, replace `% C` with division-free 64-bit fixed-point scaling `uint((ulong(hi) * C) >> 32u)`.)

## Tested Matrix

Contributions from other Apple Silicon generations (M1/M2/M3/M5) and macOS versions are welcome via Issues or PRs:

| Device | macOS / Build | Result |
|---|---|---|
| Apple M4 | macOS 26.5.2 (`25F84`) | **Reproduces (4/4 FAIL, 6/6 control PASS)** |
| Apple M3 Max (30-core GPU) | macOS 15.7.4 (`24G517`) | **Reproduces (4/4 FAIL, 6/6 control PASS)** |

---

## Second Metal Shader Compiler Bug in This Repository

We found a second, independent silent miscompilation bug on the same **Apple M4 (`macOS 26.5.2 / 25F84`)** setup (**Apple Feedback Assistant ID:** `FB26081331`, filed 2026-12-22):

- **[`thread-array-postloop-zero/`](thread-array-postloop-zero/README.md):** Constant-indexed loads (`w[0]`, `w[1]`, `w[N-1]`) from a thread-private 32-/64-bit array (`int`, `uint`, `float`, `int64_t`) with **`N >= 33`** silently return **`0`** after a dynamic-bound read-only loop (under both `Default` & `Size` optimization levels and `MTLMathMode.safe`; passes 24/24 on Apple M3 Max / `macOS 15.7.4`).
- Quick run for both bugs:
  ```bash
  swift metal_m4_udiv_shr32_repro.swift
  swift thread-array-postloop-zero/metal_m4_thread_array_repro.swift
  ```
