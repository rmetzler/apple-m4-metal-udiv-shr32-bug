# Apple Feedback Assistant Report — Metal Shader Compiler Miscompilation on Thread-Private Arrays (`N >= 33`)

- **Feedback ID:** `FB26081331` (filed 2026-12-22, status: Open — Developer Technologies & SDKs / Metal, macOS)
- **Related Report:** `FB26066315` (separate Metal Shader Compiler bug on `uint(x >> 32u) / C`)

## Title
**Metal Shader Compiler silently returns `0` for constant-indexed loads from thread-private 32-/64-bit arrays (`N >= 33`) after a dynamic-bound read-only loop (Apple M4, macOS 26.5.2; passes on M3 Max / macOS 15.7.4)**

## Area / Product
Developer Tools / Metal / Metal Shader Compiler (macOS)

## Environment
- **Affected Hardware / OS:** Apple M4 (MacBook Air, arm64) — macOS 26.5.2 (Build `25F84`) — **Reproduces (12/12 FAIL, 12/12 controls PASS)**
- **Unaffected Comparison Device:** Apple M3 Max (30-core GPU, arm64) — macOS 15.7.4 (Build `24G517`) — **Does NOT reproduce (24/24 PASS)** → regression in macOS 26.x Metal compiler or M4-specific backend/pass issue
- **Compiler / Runtime:** Runtime `MTLDevice.makeLibrary(source:options:)` (Apple Swift 6.3.3 / macOS 26.5.2 CLT)
- **Optimization & Math Modes:** Reproduces under **both** `MTLLibraryOptimizationLevel.default` and `MTLLibraryOptimizationLevel.size`, and with **`MTLMathMode.safe`** enabled

## Summary
When a Metal compute kernel declares a thread-private array `T w[N]` of a **32-bit or 64-bit scalar type** (`int`, `uint`, `float`, `int64_t`) with **`N >= 33`** elements, writes to it in a loop with a runtime `constant`-buffer bound `dom`, and then executes a **read-only** indexed loop over `w[x]` (e.g. a sum or max reduction), **all subsequent constant-indexed loads** (`w[0]`, `w[1]`, `w[N - 1]`) silently return **`0`** — even though the preceding read-only loop read every element of `w[]` correctly!

The cutoff is sharp at exactly 1 element: `int w[32]` (`128 B`) produces exact results, while `int w[33]` (`132 B`) and every larger size (`48`, `64`, `128`, `256`, `512`) return `0`.

## Minimal 8-Line MSL Reproducer
```metal
#include <metal_stdlib>
using namespace metal;

kernel void bug_repro(
    constant uint& dom [[buffer(0)]],   // dom = 33 (or 64, 128, 256)
    device int* out [[buffer(1)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid != 0u) return;
    int w[33];                          // <= 32: PASS | >= 33: FAIL
    for (uint x = 0u; x < dom; ++x) w[x] = -16;
    int s = 0;
    for (uint x = 0u; x < dom; ++x) s += w[x];
    out[0] = s;     // = -528  (CORRECT)
    out[1] = w[0];  // = 0     (WRONG! Expected -16)
    out[2] = w[1];  // = 0     (WRONG! Expected -16)
    out[3] = w[32]; // = 0     (WRONG! Expected -16)
}
```

## Exact Isolation & Control Matrix (Apple M4, macOS 26.5.2 / `25F84`)

| Case | Expected `(sum, w[0], w[1], w[last])` | Actual on Apple M4 | Status |
|---|---|---|---|
| `int w[32]` (`128 B`, `dom=32`) | `(-512, -16, -16, -16)` | `(-512, -16, -16, -16)` | **PASS** |
| `int w[33]` (`132 B`, `dom=33`) | `(-528, -16, -16, -16)` | `(-528, 0, 0, 0)` | **FAIL** |
| `int w[64]` (`256 B`, `dom=64`) | `(-1024, -16, -16, -16)` | `(-1024, 0, 0, 0)` | **FAIL** |
| `int w[256]` (`1024 B`, `dom=256`) | `(-4096, -16, -16, -16)` | `(-4096, 0, 0, 0)` | **FAIL** |
| `uint w[64]` (`val=42u`, `dom=64`) | `(2688, 42, 42, 42)` | `(2688, 0, 0, 0)` | **FAIL** |
| `float w[64]` (`val=7.0f`, `dom=64`) | `(448, 7, 7, 7)` | `(448, 0, 0, 0)` | **FAIL** |
| `int64_t w[64]` (`val=-16`, `dom=64`) | `(-1024, -16, -16, -16)` | `(-1024, 0, 0, 0)` | **FAIL** |
| `int16_t w[512]` (`1024 B`, `dom=512`) | `(-8192, -16, -16, -16)` | `(-8192, -16, -16, -16)` | **PASS** |
| Control 1: `int w[64]` **without** read-only loop | `(-1024, -16, -16, -16)` | `(-1024, -16, -16, -16)` | **PASS** |
| Control 2: `int w[64]` with compile-time `64u` bound | `(-1024, -16, -16, -16)` | `(-1024, -16, -16, -16)` | **PASS** |
| Control 3: `int w[64]` + trailing dynamic read `w[zidx]` | `(-1024, -16, -16, -16)` | `(-1024, -16, -16, -16)` | **PASS** |
| Control 4: `int w[64]` capturing `w[0]` inside the loop | `(-1024, -16, -16, -16)` | `(-1024, -16, -16, -16)` | **PASS** |

## Suspected Root Cause
All five conditions must hold simultaneously:
1. Thread-private array `T w[N]` with 32- or 64-bit scalar `T` and `N >= 33` (16-bit `int16_t` up to `512` elements is unaffected).
2. Runtime loop bound `dom` from a `constant` buffer.
3. Initial dynamic write loop over `w[x]`.
4. Subsequent read-only dynamic-indexed loop over `w[x]`.
5. Only constant-indexed loads (`w[0]`, `w[1]`, `w[N-1]`) after the read-only loop (adding a single trailing dynamic read `w[zidx]` makes `w[0]` and `w[1]` return the exact expected values again!).

This strongly suggests a bug in a **thread-private array lifetime / stack-slot promotion / dead-store or alias-analysis optimization pass** triggered once a 32-/64-bit thread-private array exceeds 32 elements: after the last dynamic-indexed loop, the compiler appears to treat the array's backing storage as dead or mis-lower constant-offset loads to `0`.

## Real-World Impact
This was originally discovered while verifying a Fast Walsh–Hadamard Transform (`int w[512]`) compute kernel against a CPU reference: the reduction loop computed `max(|w[x]|)` accurately, while the immediately following `w[0]` DC-component lookup silently returned `0` instead of `-16`. Any compute shader computing a reduction over a thread-private `float`/`int`/`uint`/`int64_t` scratch buffer (`N >= 33`) and then reading a fixed element (`w[0]`, `w[N-1]`, etc.) is vulnerable to silent data corruption.

## Steps to Reproduce
Run the zero-dependency Swift reproducer (no Xcode project required):
```bash
swift metal_m4_thread_array_repro.swift
```
Exits with status `1` when the bug reproduces (`12` failing checks across `Default` and `Size` optimization modes under `MTLMathMode.safe`) or `0` if all checks pass.

## Workarounds
1. Capture needed constant-index elements inside the read-only loop (`if (x == 0u) w0 = w[x];`).
2. Use `int16_t` / `uint16_t` where the value range permits.
3. Access post-loop elements through a runtime-supplied index buffer (`w[zidx]`).
