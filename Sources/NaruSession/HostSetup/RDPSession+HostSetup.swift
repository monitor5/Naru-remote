import Foundation
import NaruCore
import NaruHostTuning
import NaruEngine

// Host setup runtime: what the setup controller needs from the engine session (main thread, like
// every other naru_* call of RDPSession; no-ops once closed).
extension RDPSession {
    /// The server accepts Unicode key events (we ask for them at connect; the server must
    /// advertise INPUT_FLAG_UNICODE). Without it the runner never types (manual path).
    @MainActor var unicodeInputAvailable: Bool {
        guard let h = handle else { return false }
        return naru_session_unicode_input(h)
    }

    /// Starts sharing `path` as drive `name` (applied by the protocol thread; poll
    /// `sharedFolderState`). False: refused (bad name / folder) or no session.
    @MainActor @discardableResult
    func shareFolder(name: String, path: String) -> Bool {
        guard let h = handle else { return false }
        let st = naru_session_share_folder(h, name, path, 0)
        return st == NARU_SHARE_OK || st == NARU_SHARE_PENDING
    }

    @MainActor func unshareFolder(name: String) {
        guard let h = handle else { return }
        _ = naru_session_unshare_folder(h, name, 0)
    }

    @MainActor func sharedFolderState(name: String) -> naru_share_state {
        guard let h = handle else { return NARU_SHARE_STATE_NONE }
        return naru_session_shared_folder_state(h, name)
    }

    @MainActor var deviceChannelReady: Bool {
        guard let h = handle else { return false }
        return naru_session_device_channel_ready(h)
    }

    /// Raw engine statistics (nil when not connected).
    @MainActor func rawStats() -> naru_stats? {
        guard let h = handle else { return nil }
        var st = naru_stats()
        return naru_session_get_stats(h, &st) ? st : nil
    }
}

extension HostTuning.SessionObservation {
    /// What the optimizer's passive diagnosis and HEVC verification look at, from the engine
    /// statistics. `fpsWhileMoving`: the highest rate seen while frames arrived (the caller keeps it).
    init(stats st: naru_stats, fpsWhileMoving: Double?, monitorCount: Int) {
        var s = st
        func text<T>(_ tuple: inout T) -> String {
            withUnsafeBytes(of: &tuple) { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                let end = bytes.firstIndex(of: 0) ?? bytes.count
                return String(decoding: UnsafeBufferPointer(rebasing: bytes[..<end]), as: UTF8.self)
            }
        }
        let codec = text(&s.graphics)
        self.init(
            gfxCapsVersion: st.gfx_caps_version == 0 ? nil : st.gfx_caps_version,
            codec: codec.isEmpty ? nil : codec,
            hardwareDecode: st.hardware_decode_known ? st.hardware_decode : nil,
            fpsWhileMoving: fpsWhileMoving,
            decodeMs: st.decode_ms > 0 ? st.decode_ms : nil,
            rttMs: st.rtt_ms > 0 ? Double(st.rtt_ms) : nil,
            bandwidthKbps: st.bandwidth_kbps > 0 ? Double(st.bandwidth_kbps) : nil,
            transport: (st.transport_flags & NARU_TRANSPORT_UDP_GRAPHICS) != 0 ? .udp : .tcp,
            reconnectCount: Int(st.reconnects),
            desktopWidth: st.desktop_width > 0 ? Int(st.desktop_width) : nil,
            desktopHeight: st.desktop_height > 0 ? Int(st.desktop_height) : nil,
            monitorCount: monitorCount)
    }
}
