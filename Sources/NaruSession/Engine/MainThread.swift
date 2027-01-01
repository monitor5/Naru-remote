import Foundation

/// Runs `body` on the main thread, asynchronously, with main-actor isolation.
@inline(__always)
func onMain(_ body: @escaping @MainActor () -> Void) {
    DispatchQueue.main.async {
        MainActor.assumeIsolated(body)
    }
}
