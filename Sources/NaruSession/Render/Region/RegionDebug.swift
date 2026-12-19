// Default-off diagnostics for `MetalRenderer.catchUp` (renderer-coupled, so not in RectSet.swift):
//   NARU_REGION_DUMP=/path   append every call's input as one text line:
//                            "<stale x,y,w,h;...>|<mine x,y,w,h;...>"  (regionbench replays it)
//   NARU_REGION_VERIFY=1     run both catchUpRegion and catchUpReference on every call and count
//                            calls whose results differ (`RegionDebug.counters`; must stay 0).
import Foundation
import NaruEngine

enum RegionDebug {
    static let dumpPath = ProcessInfo.processInfo.environment["NARU_REGION_DUMP"]
    static let verify = ProcessInfo.processInfo.environment["NARU_REGION_VERIFY"] == "1"
    static let active = dumpPath != nil || verify

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handle: FileHandle? = {
        guard let p = dumpPath else { return nil }
        if !FileManager.default.fileExists(atPath: p) { FileManager.default.createFile(atPath: p, contents: nil) }
        let h = FileHandle(forWritingAtPath: p)
        h?.seekToEndOfFile()
        return h
    }()
    nonisolated(unsafe) private static var calls = 0
    nonisolated(unsafe) private static var mismatches = 0

    /// (calls checked, calls whose results differed)
    static var counters: (calls: Int, mismatches: Int) {
        lock.lock(); defer { lock.unlock() }
        return (calls, mismatches)
    }

    static func catchUp(_ stale: [naru_rect], coveredBy mine: [naru_rect]) -> [naru_rect] {
        if let h = handle {
            func enc(_ v: [naru_rect]) -> String { v.map { "\($0.x),\($0.y),\($0.w),\($0.h)" }.joined(separator: ";") }
            let line = enc(stale) + "|" + enc(mine) + "\n"
            lock.lock(); h.write(line.data(using: .utf8)!); lock.unlock()
        }
        let v2 = MetalRenderer.regionV2
        let out = v2 ? MetalRenderer.catchUpRegion(stale, coveredBy: mine)
                     : MetalRenderer.catchUpReference(stale, coveredBy: mine)
        if verify {
            let other = v2 ? MetalRenderer.catchUpReference(stale, coveredBy: mine)
                           : MetalRenderer.catchUpRegion(stale, coveredBy: mine)
            let same = out.count == other.count
                && zip(out, other).allSatisfy { $0.x == $1.x && $0.y == $1.y && $0.w == $1.w && $0.h == $1.h }
            lock.lock()
            if calls == 0 {
                atexit {
                    let c = RegionDebug.counters
                    FileHandle.standardError.write("RegionDebug: \(c.calls) catchUp calls verified, \(c.mismatches) mismatches\n".data(using: .utf8)!)
                }
            }
            calls += 1
            if !same { mismatches += 1 }
            lock.unlock()
        }
        return out
    }
}
