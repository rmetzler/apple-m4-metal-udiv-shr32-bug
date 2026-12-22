#!/usr/bin/env swift
// Standalone reproducer for Apple Metal Shader Compiler miscompilation:
// Thread-private 32-/64-bit array (N >= 33) + dynamic-bound init loop +
// read-only indexed loop -> subsequent constant-indexed loads (w[0], w[1], w[N-1])
// silently return 0 on Apple M4 (macOS 26.5.2 / 25F84), under both Default & Size
// optimization levels AND MTLMathMode.safe.
//
// Run on any macOS machine with Command Line Tools (no Xcode project needed):
//   swift thread-array-postloop-zero/metal_m4_thread_array_repro.swift

import Foundation
import Metal

let metalSource = """
#include <metal_stdlib>
using namespace metal;

#define MAKE_SUM_TEST(NAME, T, VAL, N) \\
kernel void NAME( \\
    constant uint& dom [[buffer(0)]], \\
    device int* out [[buffer(1)]], \\
    uint gid [[thread_position_in_grid]] \\
) { \\
    if (gid != 0u) return; \\
    T w[N]; \\
    for (uint x = 0u; x < dom; ++x) w[x] = (T)(VAL); \\
    T s = (T)0; \\
    for (uint x = 0u; x < dom; ++x) s += w[x]; \\
    out[0] = (int)s; \\
    out[1] = (int)w[0]; \\
    out[2] = (int)w[1]; \\
    out[3] = (int)w[N - 1]; \\
}

MAKE_SUM_TEST(t_int_32,   int,     -16, 32)
MAKE_SUM_TEST(t_int_33,   int,     -16, 33)
MAKE_SUM_TEST(t_int_64,   int,     -16, 64)
MAKE_SUM_TEST(t_int_256,  int,     -16, 256)
MAKE_SUM_TEST(t_uint_64,  uint,     42, 64)
MAKE_SUM_TEST(t_float_64, float,     7, 64)
MAKE_SUM_TEST(t_i64_64,   int64_t, -16, 64)
MAKE_SUM_TEST(t_i16_512,  int16_t, -16, 512)

// Control 1: no read-only loop before constant-indexed reads
kernel void ctrl_no_readloop(
    constant uint& dom [[buffer(0)]],
    device int* out [[buffer(1)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid != 0u) return;
    int w[64];
    for (uint x = 0u; x < dom; ++x) w[x] = -16;
    out[0] = -1024;
    out[1] = w[0];
    out[2] = w[1];
    out[3] = w[63];
}

// Control 2: compile-time constant loop bound (64u)
kernel void ctrl_const_bound(
    constant uint& dom [[buffer(0)]],
    device int* out [[buffer(1)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid != 0u) return;
    (void)dom;
    int w[64];
    for (uint x = 0u; x < 64u; ++x) w[x] = -16;
    int s = 0;
    for (uint x = 0u; x < 64u; ++x) s += w[x];
    out[0] = s;
    out[1] = w[0];
    out[2] = w[1];
    out[3] = w[63];
}

// Control 3: trailing dynamic-indexed read keeps w[] alive
kernel void ctrl_trailing_dyn_read(
    constant uint& dom [[buffer(0)]],
    constant uint& zidx [[buffer(2)]],
    device int* out [[buffer(1)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid != 0u) return;
    int w[64];
    for (uint x = 0u; x < dom; ++x) w[x] = -16;
    int s = 0;
    for (uint x = 0u; x < dom; ++x) s += w[x];
    out[0] = s;
    out[1] = w[0];
    out[2] = w[1];
    out[3] = w[zidx];
}

// Control 4: in-loop capture of w[0], w[1], w[dom-1]
kernel void ctrl_inloop_capture(
    constant uint& dom [[buffer(0)]],
    device int* out [[buffer(1)]],
    uint gid [[thread_position_in_grid]]
) {
    if (gid != 0u) return;
    int w[64];
    for (uint x = 0u; x < dom; ++x) w[x] = -16;
    int s = 0;
    int w0 = 0;
    int w1 = 0;
    int wlast = 0;
    for (uint x = 0u; x < dom; ++x) {
        int wx = w[x];
        s += wx;
        if (x == 0u) w0 = wx;
        if (x == 1u) w1 = wx;
        if (x == dom - 1u) wlast = wx;
    }
    out[0] = s;
    out[1] = w0;
    out[2] = w1;
    out[3] = wlast;
}
"""

guard let dev = MTLCreateSystemDefaultDevice(),
      let queue = dev.makeCommandQueue() else {
    fputs("ERROR: No Metal device available.\n", stderr)
    exit(2)
}

func swVers(_ flag: String) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sw_vers")
    p.arguments = [flag]
    let pipe = Pipe()
    p.standardOutput = pipe
    try? p.run()
    p.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
}

print("Metal device: \(dev.name)")
print("macOS:        \(swVers("-productVersion")) (Build \(swVers("-buildVersion")))")
print("")

struct CaseSpec {
    let name: String
    let dom: UInt32
    let exp: (Int32, Int32, Int32, Int32)
    let hasZidx: Bool
}

let cases: [CaseSpec] = [
    CaseSpec(name: "t_int_32",               dom: 32,  exp: (-512,  -16, -16, -16), hasZidx: false),
    CaseSpec(name: "t_int_33",               dom: 33,  exp: (-528,  -16, -16, -16), hasZidx: false),
    CaseSpec(name: "t_int_64",               dom: 64,  exp: (-1024, -16, -16, -16), hasZidx: false),
    CaseSpec(name: "t_int_256",              dom: 256, exp: (-4096, -16, -16, -16), hasZidx: false),
    CaseSpec(name: "t_uint_64",              dom: 64,  exp: (2688,   42,  42,  42), hasZidx: false),
    CaseSpec(name: "t_float_64",             dom: 64,  exp: (448,     7,   7,   7), hasZidx: false),
    CaseSpec(name: "t_i64_64",               dom: 64,  exp: (-1024, -16, -16, -16), hasZidx: false),
    CaseSpec(name: "t_i16_512",              dom: 512, exp: (-8192, -16, -16, -16), hasZidx: false),
    CaseSpec(name: "ctrl_no_readloop",       dom: 64,  exp: (-1024, -16, -16, -16), hasZidx: false),
    CaseSpec(name: "ctrl_const_bound",       dom: 64,  exp: (-1024, -16, -16, -16), hasZidx: false),
    CaseSpec(name: "ctrl_trailing_dyn_read", dom: 64,  exp: (-1024, -16, -16, -16), hasZidx: true),
    CaseSpec(name: "ctrl_inloop_capture",    dom: 64,  exp: (-1024, -16, -16, -16), hasZidx: false),
]

let modes: [(String, MTLLibraryOptimizationLevel, Bool)] = [
    ("Default + MTLMathMode.safe", .default, true),
    ("Size    + MTLMathMode.safe", .size, true),
]

var bugCount = 0

for (label, optLevel, useSafeMath) in modes {
    let opts = MTLCompileOptions()
    opts.optimizationLevel = optLevel
    if #available(macOS 15.0, *), useSafeMath {
        opts.mathMode = .safe
    }
    let lib = try dev.makeLibrary(source: metalSource, options: opts)
    print("=== \(label) ===")
    var zidx: UInt32 = 0
    let bZidx = dev.makeBuffer(bytes: &zidx, length: 4, options: .storageModeShared)!

    for c in cases {
        let fn = lib.makeFunction(name: c.name)!
        let pso = try dev.makeComputePipelineState(function: fn)
        var dom = c.dom
        let bDom = dev.makeBuffer(bytes: &dom, length: 4, options: .storageModeShared)!
        var initOut: [Int32] = [999, 999, 999, 999]
        let bOut = dev.makeBuffer(bytes: &initOut, length: 16, options: .storageModeShared)!

        let cb = queue.makeCommandBuffer()!
        let enc = cb.makeComputeCommandEncoder()!
        enc.setComputePipelineState(pso)
        enc.setBuffer(bDom, offset: 0, index: 0)
        enc.setBuffer(bOut, offset: 0, index: 1)
        if c.hasZidx {
            enc.setBuffer(bZidx, offset: 0, index: 2)
        }
        enc.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        let ptr = bOut.contents().bindMemory(to: Int32.self, capacity: 4)
        let got = (ptr[0], ptr[1], ptr[2], ptr[3])
        let ok = (got == c.exp)
        if !ok { bugCount += 1 }
        let padName = c.name.padding(toLength: 24, withPad: " ", startingAt: 0)
        print("  [\(ok ? "PASS" : "FAIL")] \(padName) got=\(got)  expected=\(c.exp)")
    }
    print("")
}

print(bugCount > 0
    ? "RESULT: BUG REPRODUCED (\(bugCount) failing checks across optimization modes)."
    : "RESULT: ALL PASSED (bug NOT reproduced on this GPU/OS).")
exit(bugCount > 0 ? 1 : 0)
