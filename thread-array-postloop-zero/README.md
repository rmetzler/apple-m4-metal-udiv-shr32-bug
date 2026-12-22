# Apple M4 Metal Shader Compiler Bug #2: Constant-Indexed Reads from Thread-Private Arrays (`N >= 33`) Return `0`

Minimal standalone reproducer for a second Metal Shader Compiler silent miscompilation bug observed on **Apple M4** (`macOS 26.5.2`, Build `25F84`), reproducing under **both** `MTLLibraryOptimizationLevel.default` and `.size`, and with **`MTLMathMode.safe`**.

> **Apple Feedback Assistant ID:** `FB26081331` (filed 2026-12-22, status: Open)  
> See [`APPLE_FEEDBACK_REPORT.md`](APPLE_FEEDBACK_REPORT.md) for the full report text.

## Minimal 8-Line Reproducer

```metal
kernel void bug_repro(
    constant uint& dom [[buffer(0)]],   // dom = 33 (or 64, 128, 256)
    device int* out [[buffer(1)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid != 0u) return;
    int w[33];                          // <= 32 (128 B): PASS | >= 33 (132 B): FAIL!
    for (uint x = 0u; x < dom; ++x) w[x] = -16;
    int s = 0;
    for (uint x = 0u; x < dom; ++x) s += w[x];
    out[0] = s;     // = -528  (PASS)
    out[1] = w[0];  // = 0     (FAIL! Expected -16)
    out[2] = w[1];  // = 0     (FAIL! Expected -16)
    out[3] = w[32]; // = 0     (FAIL! Expected -16)
}
```

Affects **`int`**, **`uint`**, **`float`**, and **`int64_t`** starting at **exactly `N = 33`** (`int16_t` up to `512` elements is unaffected).

## Quick Run (No Xcode Project Required)

```bash
swift thread-array-postloop-zero/metal_m4_thread_array_repro.swift
```

Exits with status `0` if Metal produces exact results, or `1` if the miscompilation is reproduced.

## Tested Matrix

Contributions from other Apple Silicon generations (M1/M2/M3/M4/M5) and macOS versions are very welcome via Issues or PRs:

| Device | macOS / Build | Result |
|---|---|---|
| Apple M4 | macOS 26.5.2 (`25F84`) | **Reproduces (12/12 FAIL across Default & Size + `MTLMathMode.safe`, 12/12 control PASS)** |
| Apple M3 Max (30-core GPU) | macOS 15.7.4 (`24G517`) | Does not reproduce (24/24 PASS across Default & Size + `MTLMathMode.safe`) |
