// FrameInterpolator: processing level choice and adaptation (architecture.md §4.4).
import CoreVideo
import Foundation
import Metal
import QuartzCore

extension FrameInterpolator {
    /// The level to use now: the wanted one if its session is ready, else the nearest ready
    /// one (asking for the wanted one in the background). nil = nothing ready yet.
    func activeLevelLocked() -> Int? {
        guard let backend, !levelSizes.isEmpty else { return nil }
        let want = min(level, levelSizes.count - 1)
        var order = [want]
        order += (0..<levelSizes.count).filter { $0 != want }.sorted { abs($0 - want) < abs($1 - want) }
        for (i, lv) in order.enumerated() {
            // Only the wanted level is started; others are used if they happen to be ready.
            let st = i == 0 ? backend.prepare(width: levelSizes[lv].0, height: levelSizes[lv].1)
                            : backend.state(width: levelSizes[lv].0, height: levelSizes[lv].1)
            if st == .ready { return lv }
            if case .failed(let msg)? = st {
                stats.lastError = msg
                if i == 0, lv < levelSizes.count - 1, lv == level { level = lv + 1 } // size not runnable here
            }
        }
        return nil
    }

    /// Every phase of a pair was dropped because the estimate says it cannot be ready in time. No
    /// job runs then, so nothing would ever correct the estimate: seen on glass, where one cold
    /// first pair (59 ms) on a 60 Hz display stopped interpolation for good. After a short streak
    /// forget the estimate and try a pair again, at a smaller processing size when there is one;
    /// if that fails too the next retry waits twice as long (at most ~8 s of 30 fps frames).
    func noteUnreachableLocked() {
        unreachablePairs += 1
        plannedSinceUnreachable = 0
        guard unreachablePairs >= unreachableRetryAfter else { return }
        unreachablePairs = 0
        unreachableRetryAfter = min(unreachableRetryAfter * 2, 240)
        avgJob = 0
        recentJobs.removeAll()
        seedSamples = 3
        overrunPairs = 0
        calmPairs = 0
        if level < levelSizes.count - 1 {
            level += 1
            warmupPairs = 5
            _ = backend?.prepare(width: levelSizes[level].0, height: levelSizes[level].1)
        }
    }

    func processingEstimateLocked() -> Double {
        var base = avgJob * 1.2
        if recentJobs.count >= 4 {
            let s = recentJobs.sorted()
            base = max(base, s[min(s.count - 1, Int(Double(s.count) * 0.9))])
        }
        return (base > 0 ? base : 0.010) + sched.tuning.scheduleMarginMs / 1000
    }

    func adaptLevelLocked(elapsed: Double, interval: Double, tuning: InterpolationTuning) {
        guard interval > 0 else { return }
        // The first pairs on a fresh session are slow (model warm-up): do not judge them.
        if warmupPairs > 0 { warmupPairs -= 1; return }
        let frac = elapsed / interval
        if frac > tuning.stepDownFraction { overrunPairs += 1 } else { overrunPairs = 0 }
        if overrunPairs >= 2, level < levelSizes.count - 1 {
            overrunPairs = 0
            warmupPairs = 5
            level += 1
            calmPairs = 0
            _ = backend?.prepare(width: levelSizes[level].0, height: levelSizes[level].1)
        } else if frac < tuning.stepUpFraction {
            calmPairs += 1
            if calmPairs >= tuning.stepUpPairs, level > 0 {
                level -= 1
                calmPairs = 0
                warmupPairs = 5
                _ = backend?.prepare(width: levelSizes[level].0, height: levelSizes[level].1)
            }
        } else {
            calmPairs = 0
        }
    }
}
