// regionbench: MetalRenderer.catchUpReference (the original O(n·m + m²) scan) vs catchUpRegion
// (RectSet), same binary, release build.
//
//   cd Tools/harness/regionbench && swift build -c release -Xswiftc -enable-testing
//   .build/release/regionbench [dump=FILE ...]    (FILE: NARU_REGION_DUMP output of a session)
//   .build/release/regionbench pixels [dump=FILE ...]   (end-to-end copy check, see Pixels.swift)
//
// Synthetic: N 64-px tiles (stale = the same N tiles, as the review measured) in four orders;
// "missing" drops 10 % of this frame's tiles. Prints the median µs per call of 7 timed runs.
import Foundation
import NaruEngine
@testable import NaruRender
@testable import NaruSession

setvbuf(stdout, nil, _IOLBF, 0)
if CommandLine.arguments.dropFirst().first == "pixels" {
    runPixels(CommandLine.arguments.dropFirst(2).filter { $0.hasPrefix("dump=") }.map { String($0.dropFirst(5)) })
    exit(0)
}

struct RNG {
    var s: UInt64
    mutating func next() -> UInt64 {
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}

@inline(never) func sink(_ v: [DirtyRect]) -> Int { v.count }

/// Median µs per call of `calls` (each a (stale, mine) pair), 7 runs of ≥ 20 ms.
func time(_ calls: [([DirtyRect], [DirtyRect])], _ f: ([DirtyRect], [DirtyRect]) -> [DirtyRect]) -> Double {
    var runs: [Double] = []
    var acc = 0
    for _ in 0..<7 {
        var n = 0
        let t0 = DispatchTime.now().uptimeNanoseconds
        var t1 = t0
        repeat {
            for (s, m) in calls { acc &+= sink(f(s, m)) }
            n += 1
            t1 = DispatchTime.now().uptimeNanoseconds
        } while t1 - t0 < 20_000_000
        runs.append(Double(t1 - t0) / 1000 / Double(n * calls.count))
    }
    if acc == -1 { print("") }
    return runs.sorted()[3]
}

func same(_ a: [DirtyRect], _ b: [DirtyRect]) -> Bool {
    a.count == b.count && zip(a, b).allSatisfy { $0.x == $1.x && $0.y == $1.y && $0.w == $1.w && $0.h == $1.h }
}

func row(_ name: String, _ calls: [([DirtyRect], [DirtyRect])]) {
    for (s, m) in calls where !same(MetalRenderer.catchUpReference(s, coveredBy: m), MetalRenderer.catchUpRegion(s, coveredBy: m)) {
        print("MISMATCH in \(name)"); exit(1)
    }
    let a = time(calls, MetalRenderer.catchUpReference)
    let b = time(calls, MetalRenderer.catchUpRegion)
    print(name.padding(toLength: 44, withPad: " ", startingAt: 0) + String(format: "%10.2f %10.2f %8.2fx", a, b, a / b))
}

print("case (µs per call)".padding(toLength: 44, withPad: " ", startingAt: 0) + " reference     region  speedup")
var g = RNG(s: 42)
let sizes = (ProcessInfo.processInfo.environment["SIZES"] ?? "96,420,1000,4000").split(separator: ",").map { Int($0)! }
for n in sizes {
    let cols = n <= 16 ? 4 : n <= 96 ? 12 : n <= 420 ? 30 : n <= 1000 ? 40 : 80
    var grid: [DirtyRect] = []
    for i in 0..<n { grid.append(DirtyRect(x: Int32((i % cols) * 64), y: Int32((i / cols) * 64), w: 64, h: 64)) }
    var shuffled = grid
    for i in stride(from: shuffled.count - 1, to: 0, by: -1) { shuffled.swapAt(i, g.int(i + 1)) }
    let missing = grid.filter { _ in g.int(10) != 0 }
    row("\(n) sorted", [(grid, grid)])
    row("\(n) reverse", [(Array(grid.reversed()), Array(grid.reversed()))])
    row("\(n) shuffled", [(shuffled, shuffled)])
    row("\(n) missing (mine -10 %)", [(grid, missing)])
    // the renderer's shapes: ≤ 64 stale rects or one bounding box / whole buffer vs n tiles
    let box = MetalRenderer.boundingBox(grid)
    row("\(n) box vs tiles + 2nd call", [([box], grid), (grid, [box])])
    row("\(n) 64 stale vs tiles", [(Array(shuffled.prefix(64)), grid)])
}

// Real distributions: every recorded call replayed.
for a in CommandLine.arguments.dropFirst() where a.hasPrefix("dump=") {
    let path = String(a.dropFirst(5))
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { print("cannot read \(path)"); continue }
    func parse(_ s: Substring) -> [DirtyRect] {
        s.split(separator: ";").map { p in
            let v = p.split(separator: ",").map { Int32($0)! }
            return DirtyRect(x: v[0], y: v[1], w: v[2], h: v[3])
        }
    }
    let calls = text.split(separator: "\n").map { line -> ([DirtyRect], [DirtyRect]) in
        let parts = line.split(separator: "|", omittingEmptySubsequences: false)
        return (parse(parts[0]), parse(parts[1]))
    }
    row("real \((path as NSString).lastPathComponent) (\(calls.count) calls)", calls)
}
