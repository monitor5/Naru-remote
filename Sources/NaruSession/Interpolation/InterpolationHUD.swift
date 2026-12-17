import Foundation

/// HUD rows for frame interpolation, localized (keys are the English text, Korean in
/// Resources/ko.lproj/Localizable.strings). Self-contained (no L10n dependency) so the
/// Interpolation folder still builds alone in the headless harness.
///
/// MetalRenderer.interpolationHUDRows(now:) computes the rates and calls `rows(...)`.
enum InterpolationHUD {
    static func tr(_ key: String) -> String { Bundle.main.localizedString(forKey: key, value: key, table: nil) }
    static func fmt(_ key: String, _ args: CVarArg...) -> String { String(format: tr(key), arguments: args) }

    static func label(_ r: InterpSkipReason) -> String { tr(r.label) }

    /// One row while interpolation is off or not running (`reason`: nil = off).
    static func inactiveRows(unavailableReason reason: String?) -> [(String, String)] {
        [(tr("Interpolation"), reason.map(localizedReason) ?? tr("off"))]
    }

    /// The renderer's English reasons ("unavailable (needs macOS 26)", "off (10-bit / HDR stream)").
    static func localizedReason(_ r: String) -> String { tr(r) }

    static func rows(stats s: InterpolationStats, mode: InterpolationMode, outFPS: Double, generatedPerS: Double,
                     droppedPerS: Double) -> [(String, String)] {
        let modeText: String
        switch mode {
        case .off: modeText = tr("off")
        case .auto: modeText = "auto"
        case .fixed(let n): modeText = "×\(n)"
        }
        var skips: [String] = []
        for r in InterpSkipReason.allCases where s.skipped(r) > 0 { skips.append("\(label(r)) \(s.skipped(r))") }
        return [
            (tr("Interpolation"), "\(s.backend) · \(modeText) (×\(s.multiplier))"),
            (tr("Source fps"), String(format: "%.1f", s.sourceFPS)),
            (tr("Output fps"), fmt("%@ (generated %@/s)", String(format: "%.0f", outFPS), String(format: "%.0f", generatedPerS))),
            (tr("Generated / dropped"), "\(s.generatedShown) / \(s.generatedDropped) (\(String(format: "%.0f", droppedPerS))/s)"),
            (tr("Method"), fmt("exact shift %llu · model %llu", s.translatedPairs, s.modelPairs)),
            (tr("Processing"), String(format: "%.1f ms (VT %.1f ms), ", s.avgProcessingMs, s.avgModelMs)
                + fmt("+%@ ms latency", String(format: "%.0f", s.realFrameDelayMs))),
            (tr("Processing size"), s.processingWidth > 0
                ? String(format: "%d×%d @ %.2f, L%d", s.processingWidth, s.processingHeight, s.processingScale, s.level)
                : "—"),
            (tr("Skipped"), skips.isEmpty ? "—" : skips.joined(separator: ", ")),
        ]
    }
}
