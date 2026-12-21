#!/usr/bin/env swift
// Minimal standalone reproducer for Apple Silicon (M4) Metal shader compiler bug:
//   Unsigned 32-bit division/modulo by a non-power-of-2 constant on `uint(x >> 32u)`
//   reads the LOWER 32-bit half (`lo`) instead of the UPPER 32-bit half (`hi`)
//   for the Granlund-Montgomery `umulh` instruction, while still reading `hi` for
//   subsequent subtraction/addition instructions.
//
// Run: `swift metal_m4_udiv_shr32_repro.swift`
// Exit code: 0 if correct, 1 if compiler miscompilation is reproduced.

import Foundation
import Metal

let mslSource = """
#include <metal_stdlib>
using namespace metal;

kernel void repro_udiv_shr32(
    device const ulong* inp [[buffer(0)]],
    device const uint* dyn_div [[buffer(1)]],
    device uint* out [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid != 0u) return;
    ulong x = inp[0];
    uint hi = uint(x >> 32u);
    uint hi_vec = as_type<uint2>(x).y;

    // Buggy cases (unsigned div/mod by non-power-of-2 constant on `uint(x >> 32u)`):
    out[0] = hi;
    out[1] = hi / 1000000u;     // BUG: evaluates lo / 1000000u
    out[2] = hi % 1000000u;     // BUG: evaluates hi - (lo / 1000000u) * 1000000u
    out[3] = hi / 1000u;        // BUG: evaluates lo / 1000u
    out[4] = hi / 7u;           // BUG: uses mulhi(lo, M7) in Granlund-Montgomery add-shift

    // Control cases (all produce exact expected results):
    out[5] = hi_vec / 1000000u;         // OK via as_type<uint2>(x).y
    out[6] = hi_vec % 1000000u;         // OK via as_type<uint2>(x).y
    out[7] = hi / dyn_div[0];           // OK with dynamic divisor
    out[8] = uint(x >> 33u) / 1000000u; // OK with shift != 32
    out[9] = mulhi(hi, 0x431bde83u);    // OK with explicit mulhi()
}
"""

guard let device = MTLCreateSystemDefaultDevice() else {
    fputs("Error: No Metal device available.\n", stderr)
    exit(2)
}

let opts = MTLCompileOptions()
opts.mathMode = .safe // Bug reproduces even with safe math (fastMath disabled)

let lib = try! device.makeLibrary(source: mslSource, options: opts)
let fn = lib.makeFunction(name: "repro_udiv_shr32")!
let pso = try! device.makeComputePipelineState(function: fn)
let queue = device.makeCommandQueue()!

var inputVal: UInt64 = 0xce0e_05fb_1400_3db7
var dynDiv: UInt32 = 1_000_000
let bIn = device.makeBuffer(bytes: &inputVal, length: MemoryLayout<UInt64>.size, options: .storageModeShared)!
let bDiv = device.makeBuffer(bytes: &dynDiv, length: MemoryLayout<UInt32>.size, options: .storageModeShared)!
let bOut = device.makeBuffer(length: 10 * MemoryLayout<UInt32>.size, options: .storageModeShared)!

let cb = queue.makeCommandBuffer()!
let enc = cb.makeComputeCommandEncoder()!
enc.setComputePipelineState(pso)
enc.setBuffer(bIn, offset: 0, index: 0)
enc.setBuffer(bDiv, offset: 0, index: 1)
enc.setBuffer(bOut, offset: 0, index: 2)
enc.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
enc.endEncoding()
cb.commit()
cb.waitUntilCompleted()

let got = Array(UnsafeBufferPointer(
    start: bOut.contents().bindMemory(to: UInt32.self, capacity: 10),
    count: 10
))

let hi = UInt32(inputVal >> 32)
let lo = UInt32(truncatingIfNeeded: inputVal)
let exp: [UInt32] = [
    hi,
    hi / 1_000_000,
    hi % 1_000_000,
    hi / 1_000,
    hi / 7,
    hi / 1_000_000,
    hi % 1_000_000,
    hi / dynDiv,
    UInt32(inputVal >> 33) / 1_000_000,
    UInt32((UInt64(hi) * 0x431b_de83) >> 32)
]
let labels = [
    "hi = uint(x >> 32u)",
    "hi / 1000000u",
    "hi % 1000000u",
    "hi / 1000u",
    "hi / 7u",
    "as_type<uint2>(x).y / 1000000u [control]",
    "as_type<uint2>(x).y % 1000000u [control]",
    "hi / dyn_div[0]                [control]",
    "uint(x >> 33u) / 1000000u      [control]",
    "mulhi(hi, 0x431bde83u)         [control]"
]

print("Metal device: \(device.name)")
print(String(format: "Input x = 0x%016llx (hi = 0x%08x = %u, lo = 0x%08x = %u)", inputVal, hi, hi, lo, lo))
print("Compile options: MTLMathMode.safe")
print("")

var failures = 0
for i in 0..<10 {
    let ok = got[i] == exp[i]
    if !ok { failures += 1 }
    let status = ok ? "PASS" : "FAIL"
    let padded = labels[i].padding(toLength: 42, withPad: " ", startingAt: 0)
    print(String(format: "[%@] %@ got=%10u  expected=%10u",
                 status, (padded as NSString), got[i], exp[i]))
}

// Verify exact miscompilation signature for `hi / 7u`:
let tBug = UInt32((UInt64(lo) * 0x2492_4925) >> 32)
let q7Bug = ((hi &- tBug) >> 1 &+ tBug) >> 2
if got[4] == q7Bug {
    print("\nConfirmed AGX umulh sub-register mismatch on hi / 7u:")
    print("  (((hi - mulhi(lo, 0x24924925)) >> 1) + mulhi(lo, 0x24924925)) >> 2 == \(q7Bug)")
}

exit(failures == 0 ? 0 : 1)
