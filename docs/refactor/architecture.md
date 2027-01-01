# Naru v2 리팩토링 아키텍처

기준: `refactor/v2` @ de3318c. 아래의 `파일:줄`은 모두 이 커밋 기준이다. 경로 약어는 다음과 같다.
SWC = `Sources/NaruSession/Window/SessionWindowController.swift`, MR = `Sources/NaruSession/Render/MetalRenderer.swift`, MDV = `Sources/NaruSession/Render/MetalDesktopView.swift`, RS = `Sources/NaruSession/Engine/RDPSession.swift`, NS = `Sources/NaruRDP/session/naru_session.c`.

## 0. 원칙

- 한 커밋에는 **옮기기**와 **논리 변경** 중 하나만 담는다. 커밋마다 `swift build`와 `swift test`가 통과해야 하고, `git revert` 한 번으로 되돌릴 수 있어야 한다.
- 락, 타이머 주기와 tolerance, 메인 스레드로 넘기는 순서, teardown 순서, env/UserDefaults 키 이름은 바꾸지 않는다.
- 순수 정책은 Foundation만 쓰는 `NaruCore`에 둔다. 이렇게 하는 실익이 하나 있다. NaruSession에 의존하는 테스트 타깃은 정적 FreeRDP xcframework를 링크해야 해서 빌드가 느린데, NaruCore 테스트는 FreeRDP를 링크하지 않는다. 그래서 정책 테스트를 빠르게 자주 돌릴 수 있다.
- 지금 `swift test`가 도는 것은 `Tests/NaruModelTests` 하나뿐이다(`Package.swift`의 testTarget). 나머지 검증은 `build/*` 하네스가 맡고 있는데, 이 하네스들은 `Sources/...`를 **심볼릭 링크로 직접 가리킨다**(약 40개: `build/hdr-tests/present/*/Sources/NaruSession`, `build/multimon-tests/geom/Sources/NaruMultiMon/*.swift`, `build/multimon-tests/chrome/Sources/Chrome/*.swift`, `build/hostsetup-tests/Sources/HostSetupCore`, `build/perf/harness/Sources/*` 등). 그래서 파일을 옮기는 커밋에는 반드시 링크 갱신이 함께 들어가야 한다(5절 1단계).

---

## 1. 현재 의존 그래프 (타입 단위)

### 1.1 분류

| 타입 (파일) | AppKit 창 | Metal | C 파사드 | 순수 |
|---|---|---|---|---|
| SessionWindow, SessionWindowController (SWC) | ● | (렌더러 보유) | ● `naru_cert_decision`, `NARU_LAYOUT_*`, `naru_layout_status_string` (SWC:1144, 2322-2325), `colourInfo` 요약 (SWC:1383) | 일부 |
| MonitorWindowController (`Window/MonitorWindowController.swift`) | ● | | | |
| SessionChromeController / ConnectionBar / ChromeStrings (`Window/Chrome/`) | ● | | | ChromeCore의 `EdgeRevealDetector`(:128), `FullScreenRecovery`(:230)는 순수 |
| OverlayModel / NoticeModel / HUDModel / OverlayHostingView (`Window/SessionOverlay.swift`:7,108,279) | ● | | | |
| SessionManager (`Engine/SessionManager.swift`), SessionMenu (`Window/SessionMenu.swift`) | ● (NSAlert, 창) | | | |
| HostSetupController (`HostSetup/HostSetupController.swift`) | ● (패널, `owner.window`) | | ● `rawStats` | |
| HostSetup/Core/* | PasteboardLender만 AppKit | | | ● 나머지 |
| MetalDesktopView (MDV) | ● NSView, CADisplayLink | ● CAMetalLayer | ● `naru_button`, `NARU_LED_CAPS_LOCK` (MDV:584, 813) | `PresentPacer` (MDV:859-951)는 순수 |
| TextInputBridge, SystemShortcutCapture, RemoteCursor(`CursorFactory`) | ● | | | `RemotePointer`는 CG만 사용 |
| DisplayArrangement(+Observer) | ● NSScreen | | | |
| MetalRenderer (MR) | | ● | ● `naru_rect`, `naru_session_lock_hdr_plane` (MR:1016-1020) | |
| Interpolation/* | | ● (+VT) | | InterpolationScheduler/Types는 순수 |
| Support.swift (`AtomicFlag`, `FrameStats`, `FrameSignal`, `FitGeometry`) | | | ● `naru_rect` (:142) | ● |
| RDPSession (RS) (+Liveness, +HostSetup) | | MetalRenderer 호출 | ● 전부 | 값 타입 (RS:9-73, 398-425) |
| MonitorEngineBridge | | | ● | `EngineMonitor`, `ServerMonitorLayout` 값 (:12, :35) |
| NetworkMonitor | (NSWorkspace 알림) | | ● `naru_net_event` | `classify` 순수 (:53) |
| KeyboardTranslator | | | ● 스캔코드 | 표 기반, 거의 순수 |
| MultiMonitorLayout, MonitorPlan | | | | ● (Foundation + NaruModel) |

### 1.2 SWC가 소유하고 다른 타입이 들여다보는 것

- **HostSetupController → SWC** (`weak var owner`, HostSetupController.swift:16, 71): `owner.inputSession`(:79, 81, 89, 97, 113, 143, 210, 218, 223, 312, 374, 402), `owner.allViews`(:90), `owner.isSessionWindow`(:85, 338), `owner.sessionWindows`(:343), `owner.window`(:138, 292), `owner.postHostSetupNotice`(:144, 148, 153, 290, 303, 420), `owner.hostSetupReconnect()`(:304), `owner.profile`(:160, 315, 387, 409), `owner.id`(:151, 158), `owner.monitorWindows.count`(:404). 반대 방향으로는 SWC가 `lazy var hostSetup = HostSetupController(owner: self)`를 가진다(SWC:61). 결과적으로 **순환**이다.
- **MonitorWindowController → SWC** (`weak var session`, MonitorWindowController.swift:19, 34): `view.host = owner`(:66), `handleLocalShortcutEvent`, `perform`(:51-52), 그리고 `closeSession`, `sessionWindowDidBecomeKey/ResignKey`, `sessionWindowOcclusionChanged`, `monitorWindowChangedScreen`(:134-159). 반대로 SWC는 `mw.show/shutdown/placeFullScreen/placeWindow/entryID/form/contentSize/isShown/view/overlayHost`를 쓴다(SWC:2179-2223). 역시 **순환**이다.
- **MetalDesktopView → SWC**는 `DesktopViewHost`(MDV:9-20)를 거친다. 다만 `inputSession: RDPSession?`이 **엔진 클래스를 그대로 노출**하고 있다. 반대로 SWC는 뷰의 `focusLost/resetInputState/backingScale/bounds/translator/pointer/monitorKey/wholeIfMissing/multiMonitorInput/inLiveResize/hdrAllowed/presentedCount/interpolationViewID`를 직접 만진다.
- **RDPSession → SWC**는 `RDPSessionDelegate`(RS:75-93)로 연결된다. RDPSession은 렌더러를 직접 쥐고 프로토콜 스레드에서 `renderer.upload(... hdrSession: engineHandle)`(RS:518-523)과 `renderer.setFramebuffer`(RS:509)를 호출한다. 렌더러는 그 `OpaquePointer`로 C 함수를 부른다(MR:1016-1020). 따라서 렌더가 엔진에 의존하는 상태다.
- **MetalRenderer → SWC**: `renderer.onDesktopShown` 클로저(SWC:267, MR:87)가 걸려 있다.
- **SessionManager ↔ SWC**: SessionManager는 controllers를 소유한다(SessionManager.swift:10). 반대로 SWC는 `SessionManager.shared.controller(owning:)`(SWC:1797; SessionMenu.swift:44)를, HostSetupController는 `SessionManager.shared.controllers`(:158)를 읽는다.
- **세션 안에서 공유되는 가변 객체**: `KeyboardTranslator`, `PointerCoalescer`, `OverlayModel`을 주 뷰와 모든 모니터 창이 함께 쓴다(SWC:2200-2202, MonitorWindowController.swift:36-42).
- **뷰별 상태를 렌더러가 보관**: `interpViews`(MR:259), `hdrViews`(MR:264), FrameSignal 탭(MDV:177-181) 모두 viewID 키로 잡혀 있다.

### 1.3 정적 상태, 싱글턴, 스위치

- 싱글턴: `SessionHub.shared`(SWC:462, 990, 994), `NetworkMonitor.shared`(SWC:789, 817, 1107-1109), `SystemShortcutCapture.shared`(SWC:1432, 1445, 1453), `HostCodecMemory.shared`(SWC:1903, 1917, 1930), `SessionManager.shared`, `ChromePreferences.shared`(SessionChromeController:32), `HostSetupController.store/practiceMode/shareBaseDirectory`(:46-50), `HostTuningStore.shared`.
- 정적 가변 상태: `MDV.presentPaced/presentOnArrival/presentJIT/presentNoVSync/immediateMove/inputTrace/readbackForTests/drawWhenHiddenForTests/nextViewID`(MDV:62-98, 110, 575, 609), `MetalRenderer.forcePerMonitorTextures`(MR:897), `RDPSession.inputCountsForTest/lastButtonForTest`(RS:337-338. 마우스 이동마다 갱신되는 핫패스다), reaper 관련 정적 변수(RS:165-169), SWC 테스트 훅(SWC:1182-1184).
- Swift 쪽 env/UserDefaults 읽기: MDV 8곳, HostSetupController 2곳, MR 1곳, FrameInterpolator:142, `Naru/main.swift` 2곳.
- C 쪽 `getenv`: `NARU_LIVENESS*`(naru_liveness.c:376), `NARU_FRAMEACK`, `NARU_INPUT_TRACE`(NS:462), `NARU_CLIP_PASTEBOARD/PREFETCH`, `NARU_TEST_CORRUPT_VIDEO`.
- 모듈 경계를 막는 결합 두 가지:
  - `NaruModel/ConnectionProfile.swift:31`이 HostTuning 안에 정의된 `OptimizationSettings`(`HostTuning/NaruOptimizer.swift:18`)를 쓴다.
  - `SessionHub.swift:76`이 `HostTuningRunner`(`HostTuning/HostTuningRunner.swift:6`, `HostTuning.FlowKind` 사용)를 쓴다.
  - 그래서 NaruCore와 NaruHostTuning이 서로를 필요로 하는 **순환**이 생긴다.

---

## 2. 목표 모듈 그래프

```
FreeRDP(bin) ← NaruEngine(C, 구 NaruRDP)
NaruCore(Foundation만) ← NaruHostTuning
NaruRender(Metal/CV/VT, NaruCore)                    ※ NaruEngine에 의존하지 않음
NaruSession(NaruCore, NaruEngine, NaruRender, NaruHostTuning; AppKit은 허용 목록 파일만)
NaruSessionUI(NaruSession, NaruRender, NaruCore, NaruHostTuning; AppKit/SwiftUI)
NaruLibraryUI(NaruCore, NaruHostTuning)
Naru(app) ← NaruSessionUI, NaruLibraryUI
Tools: naru-probe/naru-remote ← NaruEngine, NaruCore
Tests: NaruCoreTests, NaruHostTuningTests, NaruRenderTests(RegionMath만, Metal 불필요), NaruSessionTests(선택; FreeRDP 링크라 느림)
```

경계 검사는 `scripts/dev/check-boundaries.sh`가 맡는다. NaruSession에서 `import AppKit`은 PasteboardLender와 ClipboardWatcher에만, NaruRender에서 `import NaruEngine`은 0건이어야 한다.

### 2.1 NaruCore
지금의 NaruModel에서 HostTuning을 뺀 것에 아래를 더한다.

```swift
public struct OptimizationSettings: Codable, Hashable, Sendable        // NaruOptimizer.swift:18에서 이동
public enum HostTuningFlowKind: … ; /* NaruHostTuning: typealias HostTuning.FlowKind = HostTuningFlowKind */
@MainActor public protocol HostTuningRunner: AnyObject { func isConnected(profileID: UUID) -> Bool; func start(kind: HostTuningFlowKind, profileID: UUID) }
// RS:9-73에서 이동 (C 의존 init은 NaruSession의 extension으로 남김)
public struct RemoteDisplay: Equatable, Sendable { public var width, height, desktopScale, deviceScale: Int }
public enum SessionState: Equatable, Sendable { case idle, connecting, connected, reconnecting, disconnected }
public struct DisconnectReason: Sendable { errorCode: UInt32; errorName, errorText: String; errorInfo: UInt32; infoText: String; byUser, unstable, networkFailure: Bool }
public enum CredentialKind; public struct CredentialPrompt; public struct CredentialAnswer; public struct CertificatePrompt; public enum CertDecision { case reject, trustOnce, trustAlways }
public struct LinkSample: Sendable { rttMs: Int; bandwidthKbps: Int; fps: Double; decodeMs: Double }          // RS:398 LinkQuality
public struct VideoCodecSample: Sendable { capsVersion: UInt32; codec: String; codecFailures: UInt64; failureRun, gfxChannelClosed, lastFailedCodec, refreshRequests: UInt32; var isHEVC: Bool }
// MultiMonitor/MultiMonitorLayout.swift, MonitorPlan.swift 전체 + MonitorEngineBridge.swift의 EngineMonitor, ServerMonitorLayout 값 타입
// SessionPolicy/ (새로 만듦, 아래 3절)
public struct ConnectionPhaseMachine; public struct NetworkRetryPolicy; public enum DisconnectPolicy
public struct AdaptiveRetinaPolicy; public struct DisplayModePolicy; public struct CodecRecoveryPolicy
public enum DesiredDisplay; public struct MonitorLayoutModel
public struct RuntimeSwitches { public static let current: RuntimeSwitches /* 같은 env/defaults 키, 처음 쓸 때 한 번 읽음 */ }
```

**나중에 Rust로 바꿀 수 있는가**: 가능하다. SessionPolicy/의 각 타입은 "이벤트가 들어오고 결정이 나가는" 구조라서, C ABI로 `naru_policy_*_new/free`, `naru_phase_on_engine_state(h, state, now_ms, &effects)`, `naru_retina_tick(h, rtt, kbps, fps, decode_ms, now_ms) -> int8`, `naru_mode_switch_needed(h, …) -> double`, `naru_disconnect_verdict(error_info, name_ptr, flags) -> kind` 같은 함수로 옮길 수 있다. 경계를 넘는 데이터는 int, double, enum 코드, 평평한 struct, UTF-8 포인터뿐이다. **Swift에 남는 것**: Codable 프로필, SessionHub(Combine), L10n(정책은 enum을 돌려주고 문자열은 UI가 만든다), HostCodecMemory의 UserDefaults 영속화. 프로필 역직렬화는 Rust로 옮겨도 얻는 게 없다.

### 2.2 NaruHostTuning
`NaruModel/HostTuning/*`(OptimizationSettings와 FlowKind를 뺀 나머지)에 `NaruOptimizer.effective(for: ConnectionProfile, mainScreenPixels: (Int, Int)?) -> Effective`를 더한다. 이 함수는 `HostSetupController.effective(for:)`(HostSetupController.swift:55-69)에서 NSScreen 읽기만 떼어 낸 것이다.
**Rust**: 카탈로그, 권장, 스크립트 생성은 이론상 가능하지만 얻는 게 없으므로 Swift로 유지한다.

### 2.3 NaruEngine (구 NaruRDP)
공개 헤더 `include/NaruRDP.h`의 시그니처는 그대로 두고 모듈 이름만 바꾼다(다른 이름의 umbrella header를 두고 `NaruRDP.h`를 include).
**Rust**: 이미 C ABI 자체가 경계다. 바꿀 후보는 순수 판단 부분이다. `naru_liveness_tick` 판정부(naru_liveness.c:788-883), 재연결 폭주 가드(NS:986-1059), 입력 링 정책(`input/naru_input.c`), 통계 파생값(naru_stats.c:835-982). 각각을 먼저 C 안에서 순수 함수로 떼어 낸다(4절). FreeRDP 콜백 결선과 GDI는 C로 유지한다.

### 2.4 NaruRender (창 코드 없음, 엔진 의존 없음)
```swift
public struct DirtyRect: Sendable { public var x, y, w, h: Int32 }   // naru_rect와 메모리 배치 동일. NaruSession에 MemoryLayout 단언
public struct HDRPlaneView { texels: UnsafePointer<UInt32>?; width, height, stride: UInt32; dirty: DirtyRect }
public protocol HDRPlaneSource: AnyObject { func lockPlane() -> HDRPlaneView?; func unlockPlane() }   // naru_session_lock/unlock_hdr_plane 감쌈
public protocol FrameSink: AnyObject, Sendable {
    func beginOwner() -> UInt64                                                      // main
    func setFramebuffer(owner: UInt64, pixels: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int) -> UInt64  // protocol thread
    func upload(token: UInt64, base: UnsafePointer<UInt8>, stride: Int, rects: UnsafePointer<DirtyRect>, count: Int, hdr: HDRPlaneSource?)
}
public final class MetalRenderer: FrameSink { /* MR의 현재 공개 표면 그대로: draw(in:…), stats, signal, setMultiMonitor, planMonitors, applyServerMonitors, sourceRect, shownMonitorKeys, setHDRView, hdrPresentationActive, setInterpolationView/removeInterpolationView, setFrameInterpolation, setSmoothScaling, interpolationHUDRows, desktopLayoutDescription, onDesktopShown, uploadWaitStats */ }
public final class PresentPacer        // MDV:859-951
public final class FrameStats, FrameSignal, AtomicFlag; public struct FitGeometry   // Support.swift
public enum RegionMath { static func catchUp(_:coveredBy:) ; static func boundingBox(_:) ; static func clip(_:to:) ; static func coverage(_:of:) }
// Interpolation/* 전체
```
**Rust**: 없음. Metal, CoreVideo, VideoToolbox는 Swift에 남는다. RegionMath만 원리상 이식 가능하지만 핫패스라 FFI를 거칠 이유가 없다.

### 2.5 NaruSession (AppKit 창 없음)
```swift
public enum MouseButton { case left, right, middle, back, forward }
@MainActor public protocol SessionInput: AnyObject {
    func send(_ actions: [KeyAction]); func mouseMove(_ x: Int32, _ y: Int32)
    func mouseButton(_ b: MouseButton, down: Bool, _ x: Int32, _ y: Int32)
    func mouseWheel(_ delta: Int32, horizontal: Bool, _ x: Int32, _ y: Int32)
    func focusIn(capsLock: Bool); var unicodeInputAvailable: Bool { get } }
public struct ViewMetrics { var pixelWidth, pixelHeight: Int; var backingScale: Double; var inLiveResize, miniaturized: Bool }
public enum OverlayCard: Equatable { case hidden, connecting(host: String), reconnecting(ReconnectText), disconnected(DisconnectKind, detail: String) }
public enum SessionNotice { case folderNotShared(name: String, FolderProblem), micDenied, cameraDenied, switchingDisplayMode, pictureStalled, monitorLayoutRefused, monitorsTruncated(Int), serverSingleMonitor, displaysChangedOneWindow, hostSetup(String, symbol: String, duration: Double) … }
@MainActor public protocol SessionPresenting: AnyObject {
    var viewMetrics: ViewMetrics { get }
    func phaseChanged(_ p: SessionPhase); func showCard(_ c: OverlayCard); func post(_ n: SessionNotice)
    func presentCertificate(_ p: CertificatePrompt, reply: @escaping (CertDecision?) -> Void)
    func presentCredentials(_ p: CredentialPrompt, host: String, reply: @escaping (CredentialAnswer?) -> Void)
    func dismissPrompt()
    func inputFocusLost(); func inputReset(); func regainFocusIfKey() -> Bool
    func remoteDesktopResized(width: Int, height: Int); func remoteCursor(_ c: RemoteCursorState)
    func hdrAllowed(_ on: Bool); func closeRequested() }
@MainActor public final class SessionController /* RDPSessionDelegate */ {
    public init?(request: SessionRequest, mainScreenPixels: (Int, Int)?)
    public let id: UUID; public let profile: ConnectionProfile; public let optimizerAdjusted: [String]; public let renderer: MetalRenderer
    public weak var presenter: SessionPresenting?
    public var phase: SessionPhase { get }; public var state: SessionState { get }; public var input: SessionInput? { get }
    public func start(); public func reconnect(); public func teardown()
    public func viewSizeChanged(); public func setVisible(_ visible: Bool)
    public func switchDisplayMode(_ n: SessionNotice); public func hostSetupReconnect()
    public func colourRows() -> [(String, String)]; public func engineRows() -> [(String, String)] }
```
**Rust**: SessionController는 Swift 드라이버(타이머, 메인 스레드)로 남는다. 판단은 모두 NaruCore/SessionPolicy와 NaruEngine에 있으니, Rust 교체는 그 두 곳에서 일어나고 이 클래스는 호출 대상만 바뀐다. RDPSession의 콜백 결선(Unmanaged, PromptBox)은 Swift에 남는다.

### 2.6 NaruSessionUI
SWC 잔여부와 3절의 UI 컴포넌트들, MonitorWindowController, Chrome/*, SessionOverlay, HostSetupController(+Strings, 패널), MetalDesktopView, CursorFactory, TextInputBridge, SystemShortcutCapture, DisplayArrangement, SessionManager, SessionMenu가 들어간다. 공개 API는 `SessionManager`(install, shutdown, hasOpenSessions, waitForTeardown, 메뉴 항목)뿐이다. **Rust**: 대상 아님.

---

## 3. SessionWindowController 분해

표기: **[C]** = NaruCore 순수 타입(창 없이 테스트 가능), **[S]** = NaruSession 드라이버(타이머, 엔진), **[U]** = NaruSessionUI.

### 3.1 컴포넌트와 소유 상태 (현재 SWC 저장 프로퍼티는 모두 정확히 한 곳에 배정됨)

| # | 컴포넌트 | 하는 일 | 소유하는 저장 프로퍼티 (현재 줄) |
|---|---|---|---|
| 1 | **SessionController** [S] | 엔진 세션 수명주기와 위임 콜백 수신, 아래 [S]/[C] 조립 | `id`(35), `profile`(36), `optimizerAdjusted`(63), `renderer`(49; 엔진 세션보다 오래 산다), `session`(105), `state`(106), `isClosing`(109), `occluded`(210), `modeSwitchCountForTest`(497) |
| 2 | **ConnectionPhaseMachine** [C] | 단계 전이, 불안정 판정, 보류 시간 계산, 재연결 카드 문구 선택 (SWC:853-865, 941-1047) | `phase`(37), `reconnectStarts`(92), `hasConnectedOnce`(107), `lastStatus`(108), `quietConnect`(149); 상수 `unstableWindow`, `stableAfter`, `reconnectHold`, `firstFrameTimeout`(96-99) |
| 3 | **RevealWatcher** [S] | 연결 뒤 첫 새 프레임이 표시될 때까지 30 Hz로 폴링하고, 이후 phase machine에 "presented"를 알림 (SWC:1015-1040) | `revealTimer`(95) |
| 4 | **NetworkRetryPolicy** [C] + **ReconnectScheduler** [S] | 2/4/8/16/30 s 지연, 망 변경 시 1회 재연결 (SWC:1090-1114) | 정책: `networkRetries`(111) / 드라이버: `networkRetryTimer`(112), NetworkMonitor 구독 |
| 5 | **DisconnectPolicy** [C] | 사유를 `DisconnectKind`로 매핑, 원격 로그아웃 판정, 폭주 재시도 초 파싱, liveness 문구 파싱 (SWC:1050-1054, 1269-1272, 1289-1343; `RDPSession+Liveness.swift:45-50`) | 상태 없음 |
| 6 | **CredentialVault** [S] | 창별 자격 증명, 프롬프트 기본값 채우기, 저장 대기열, 한 번 신뢰한 지문 (SWC:1186-1233, 1076, 992-994, 1147) | `username`(43), `domain`(44), `password`(45), `gatewayPassword`(46), `pendingSaves`(47), `trustedOnceFingerprint`(1179) |
| 7 | **DesiredDisplay** [C] | 뷰 크기, 배율, 설정으로 RemoteDisplay 계산 (SWC:1476-1502). `fitCodecLimits`의 중복 사본(SWC:1504-1523)은 지우고 `MultiMonitorLayout.fitCodecLimits`(:304)를 씀 | 상태 없음 (상수 `maxCodecWidth`, `maxCodecMacroblocks`는 MultiMonitorLayout:300의 것을 씀) |
| 8 | **ResolutionController** [S] | can-resize 폴링, 디바운스, Display Control 리사이즈 전송, 표시 모드 전환 요청 (SWC:1587-1634, 1116-1121, 1408-1416) | `remoteSize`(118), `requestedDisplay`(119), `lastRequested`(120), `resizeReadyAt`(121), `resizeTimer`(122), `canResizeTimer`(123); 상수 `resizeDebounce`, `resizeAfterCaps`(130-131) |
| 9 | **AdaptiveRetinaPolicy** [C] | 회선/디코드 틱마다 강등·복귀 판단 (SWC:1556-1585) | `retinaDemoted`(126), `adaptiveBadTicks`(127), `adaptiveGoodTicks`(128), `adaptiveLastSwitch`(129); 상수 `adaptive*`(1533-1536) |
| 10 | **LinkMonitor** [S] | 2 s 타이머 두 개(grade, adaptive), 가림 시 정지 (SWC:1538-1554, 1681-1701, 1809-1818) | `gradeTimer`(86), `adaptiveTimer`(125) |
| 11 | **DisplayModePolicy** [C] | H.264 한계 판단, `modeSwitchNeeded`, `fitsCodec` (SWC:1939-1964, 770, 952-953) | `h264Session`(138), `lastSizeChange`(140), `lastModeSwitch`(141); 상수 `modeSwitchSettle`, `modeSwitchMinInterval`(150-151) |
| 12 | **CodecRecoveryPolicy** [C] | 실패 연속이나 GFX 닫힘을 보고 조용한 재연결, AV1 표시 결정 (SWC:1914-1937) | `codecFailuresSeen`(144), `gfxClosedSeen`(145), `lastCodecRecovery`(146) |
| 13 | **HDRStreamState** [S] | HDR 스트림 히스테리시스(켜짐은 즉시, 꺼짐은 1 s 뒤), allowed 계산 (SWC:1347-1379) | `hdrStream`(201), `hdrOffTimer`(202); 상수 `hdrOffDelay`(203) |
| 14 | **ClipboardWatcher** [S] (NSPasteboard 허용 목록) | 0.4 s changeCount 폴링, 앱 비활성 시 정지 (SWC:1638-1656, 276-283) | `clipboardTimer`(206), `lastChangeCount`(207), `appInactiveObserver`(79) |
| 15 | **PreflightRunner** [S] | 공유 폴더 사전 읽기(10 s 마감), 마이크·카메라 권한, 알림 발행 (SWC:676-726) | `preflightTask`(87), `preflightLog`(726) |
| 16 | **MonitorLayoutModel** [C] | 슬롯 키, 실효 설정, 계획 계산(입력은 디스플레이 값 배열과 maxMonitors/maxArea 정수), keyedRects, primarySlot (SWC:2004-2056) | `multiWanted`(156), `multiActive`(158), `monitorPlan`(159), `plannedLayout`(160), `serverLayout`(161), `slotKeys`(164), `keyForSlot`(165), `primaryKey`(166), `formOverride`(173), `windowSizes`(175), `windowDisplay`(176), `serverIsSingle`(178), `allPrimaryUUID`(181) |
| 17 | **MonitorLayoutNegotiator** [S] | Display Control로 배치 전송 또는 재연결, 2.5 s 무응답 시한, 서버 판정 처리 (SWC:2267-2386) | `layoutTimeout`(168), `collapseTimer`(169), `relayoutTimer`(170), `sendRetryTimer`(193) |
| 18 | **SessionWindowController** (잔여) [U] | 주 창 생성, NSWindowDelegate, 조립 루트, `SessionPresenting` 구현 | `onPhaseChange`(39), `onClose`(40), `chrome`(58), `hostSetup`(61) |
| 19 | **SessionViews** [U] | 세션의 모든 뷰에 커서·크기·HDR을 퍼뜨림. `allViews`, `sessionWindows`, `view(in:)` 제공 (SWC:1877-1891, 1119, 1127, 1366) | `desktopView`(50), `lastCursor`(191) |
| 20 | **FullScreenController** [U] | 테두리 없는 전체 화면 진입·해제, 노치, 화면 변경 복구, 최소화 뒤 재진입 (SWC:519-646, 1828-1840) | `savedWindow`(75; `SavedWindowState` 67-74), `fullScreenDisplayUUID`(76), `screenObserver`(77), `notchOverride`(81), `reenterFullScreenOnDeminiaturize`(88) |
| 21 | **OverlayPresenter** [U] | 모든 창에 같은 카드, 페이드, 0.4 s 폴백 (SWC:882-937) | `overlayModel`(51), `overlayHost`(52), `overlayTarget`(932) |
| 22 | **NoticePresenter** [U] | `SessionNotice`를 지역화해 `noticeModel.post`로 보냄 | `noticeModel`(59), `noticeHost`(64) |
| 23 | **HUDPresenter** [U] | 0.5 s HUD. 행 생성은 순수 함수 `HUDRows.make(...)`로 분리 (SWC:1660-1751, 2445-2473) | `hudModel`(53), `hudHost`(54), `hudTimer`(208), `hudLast`(209), `hudLastViewCounts`(185), `hudLastViewTime`(192) |
| 24 | **PromptPresenter** [U] | 인증서·자격 증명 시트, 중단 처리, 테스트 자동 응답 (SWC:1142-1176, 1186-1215, 1236-1262) | `activeSheet`(115), `sheetAbort`(1247); 정적 `testCertificateAnswer`, `testCredentialAnswer`, `testSheetShown`(1182-1184) |
| 25 | **KeyboardFocusController** [U] | 세션 포커스(형제 창 간 이동 포함), 시스템 단축키 캡처, ⌃⌥⌘⎋ 일시 해제, ⌘ 누른 채 keyUp 라우팅, 손쉬운 사용 안내 (SWC:1423-1471, 1755-1801, 285-300) | `sessionFocused`(184), `captureSuspended`(84), `capturingShortcuts`(113), `captureOverride`(82), `mouseDownMonitor`(85), `keyUpMonitor`(114), `hintHost`(55), `hintShown`(56) |
| 26 | **ActionRouter** [U] + **TitlebarMenu** [U] | `perform(_:)`(434-493), 로컬 단축키(419-430), chrome 모델 동기화(502-514), 제목 표시줄 "⋯" 메뉴(355-415) | 라우터: `lastActionForTest`(495) / 메뉴: `actionsMenu`(355) |
| 27 | **MonitorWindowSet** [U] | 계획에 따라 모니터 창 생성·배치·폐기, 표시 대기, 주 창 배치, 디스플레이 관찰자 (SWC:2063-2263, 2389-2441) | `monitorWindows`(162), `revealWindowsTimer`(171), `placingWindows`(195), `multiFullScreenFrame`(188), `multiAutosaveName`(190), `displayObserver`(167) |

### 3.2 호출 관계 (역참조는 좁은 프로토콜로만)

```
SessionManager[U] ─creates→ SWC[U] ─owns→ SessionController[S] ─owns→ {Phase[C],Retry[C]+Scheduler,Vault,Resolution,LinkMonitor,HDRState,Clipboard,Preflight,Negotiator, DisplayMode[C],CodecRecovery[C],AdaptiveRetina[C],MonitorLayoutModel[C]}
SessionController ─weak SessionPresenting→ SWC                 (유일한 S→U 방향)
SessionController ─owns→ RDPSession ─weak RDPSessionDelegate→ SessionController
RDPSession ─FrameSink/HDRPlaneSource→ MetalRenderer            (렌더는 엔진을 모름)
SWC ─owns→ {SessionViews, FullScreen, Overlay, Notice, HUD, Prompt, KeyboardFocus, ActionRouter, TitlebarMenu, MonitorWindowSet, chrome, hostSetup}
MetalDesktopView ─weak DesktopViewHost→ SWC     DesktopViewHost.inputSession: RDPSession? → inputSink: SessionInput?
MonitorWindowController ─weak MonitorWindowOwner→ MonitorWindowSet   (SWC 대신)
HostSetupController ─weak HostSetupHost→ SWC    (SWC 대신; 필요한 것: input, profile, id, views, windows, isSessionWindow, monitorCount, post(notice), reconnectQuietly(), sessionIDsInUse)
SessionManager 조회: controller(owning:)는 SessionManager에 남기고, KeyboardFocusController가 클로저(`isOtherFullScreenSession: (NSWindow) -> Bool`)를 주입받아 씀
```

- `MonitorWindowOwner`: `closeSession()`, `windowDidBecomeKey(view:)`, `windowDidResignKey(view:)`, `occlusionChanged()`, `windowChangedScreen(_:)`, `handleLocalShortcut(_:) -> Bool`, `perform(_:)`.
- `HostSetupHost`(@MainActor): `var input: SessionInput?`, `var profile: ConnectionProfile`, `var sessionID: UUID`, `var views: [MetalDesktopView]`, `var windows: [NSWindow]`, `var window: NSWindow?`, `func isSessionWindow(_:) -> Bool`, `var monitorCount: Int`, `func postSetupNotice(_:symbol:duration:)`, `func reconnectQuietly()`, `var sessionIDsInUse: Set<UUID>`. 이 마지막 항목이 HostSetupController.swift:158의 SessionManager 직접 조회를 대신한다.
- 타이머 소유를 옮겨도 생성 주기와 tolerance(0.01, 0.1, 0.5)는 그대로 둔다.
- teardown 순서(SWC:814-849)는 `SWC.teardown()`이 그대로 지휘한다. UI 정리 → `controller.teardown()`(engine close, timers) → `desktopView.teardown()` → `onClose`. 순서를 바꾸지 않는다.

### 3.3 창 없이 테스트할 수 있는 순수 타입 (NaruCoreTests)
- **ConnectionPhaseMachine**: 가짜 시계로 다음을 확인한다. 2회/30 s 불안정 판정, 보류 시간 0/2.5/10 s, quiet connect일 때 카드·단계 변경 없음, reconnecting 중 status 갱신.
- **AdaptiveRetinaPolicy**: 강등 3틱, 복귀 15틱과 60 s 체류, `reset(enabled:)`. 기존 `LinkPolicyTests`와 묶는다.
- **DisplayModePolicy + DesiredDisplay**: 4112×2582와 4096×2304 경계, HEVC 단일/다중, settle과 minInterval.
- **CodecRecoveryPolicy**: 두 틱 연속 실패, GFX 닫힘, 60 s 상한, AV1.
- **DisconnectPolicy**: errorInfo 0x1~0xC 표, 이름 부분일치 순서. 지금 `CONNECT`가 맨 끝에서 모든 이름을 잡는 구조(SWC:1335-1338)라 순서를 고정하는 테스트가 필요하다.
- **NetworkRetryPolicy**, **MonitorLayoutModel**(slotKey 안정성, effectiveSettings), **HUDRows.make**.
- 기대값은 **현재 코드로 생성한 골든 표**로 둔다. 동작 보존을 확인하는 것이 목적이다.

---

## 4. 나머지 큰 파일 분해 (요약)

### 4.1 naru_session.c (1608줄)
| 새 파일 | 내용 (현재 줄) | 소유 상태 |
|---|---|---|
| `session/naru_session.c` | 공개 수명주기 new/connect/disconnect/free/state, 헬퍼 (NS:40-68, 1113-1362) | `cb`, `context`, `thread`, `state`, `user_abort`, `connected` |
| `session/naru_gdi.c` | paint, resize, 포인터, 키보드 표시등 콜백 (NS:69-303) | `announced_*`, `pointer_buf/cap` |
| `channels/naru_channels.c` | disp caps, 채널 연결·해제, 오디오 포맷 (NS:304-391) | `disp`, `disp_lock`, `disp_caps_received`, `disp_max_monitors` |
| `session/naru_cmdq.c` | 명령 링: push/clear/drain/send_one, suppress 조절, layout 적용 (NS:392-653) | `cmd`(큐 전체); `input_sent`는 naru_input.c와 공유 |
| `session/naru_connect.c` | pre/post connect, authenticate, 인증서 확인, retry dialog, keepalive, 클라이언트 진입점 (NS:655-936) | 없음 |
| `session/naru_thread.c` | 프로토콜 스레드 루프와 종료 사유 (NS:937-1111) | 지역 변수 |
| `session/naru_reconnect_policy.c` (순수, 새로 만듦) | `naru_storm_note(&st, network_cause, reconnected_once, life_ms) -> {give_up, wait_ms}` (NS:1024-1046 판단부) | `short_lived` |
| `session/naru_options.c` | apply_args, load_rdp_file, set/copy_string, 자격 증명, display (NS:1175-1302) | settings만 |
| `input/naru_input_api.c` | `naru_send_*`, push_mouse, 스캔코드 (NS:1428-1554) | 없음(cmdq 호출) |
| `clipboard/…` | `naru_clipboard_local_changed`, config path, 버전, 로그 레벨 (NS:1555-1608) | `g_config_*` |

정적 함수 사이의 선언은 `naru_internal.h`에 넣는다. Package.swift의 `headerSearchPath` 목록은 그대로 둔다.
**Rust 후보**: `naru_reconnect_policy`, `naru_input.c`의 링 정책, liveness 판정.

### 4.2 MetalRenderer.swift (1570줄). 클래스 하나, **락(mutex/cond)도 하나**를 유지하고 extension 파일로 나눈다
- `MetalRenderer.swift`: 저장 상태 전부(MR:121-284, mutex가 보호하는 블록), init/deinit, 설정 (≈450줄).
- `Renderer+Pipelines.swift`: 셰이더 문자열과 파이프라인 생성 (MR:286-452).
- `DesktopStore.swift`: Slot/Region/Desktop/Plan 타입, makeSlot, makeDesktop, plannedMapLocked, beginOwner, setFramebuffer (MR:139-234, 781-983). **프레임 풀 작업은 이 파일에서 한다.**
- `RegionMath.swift`(순수, 테스트 대상): catchUp, boundingBox, fullRect, 클립과 커버리지 계산 (MR:852-892, 1147-1187의 클립 루프, 1231-1236). 앞으로 O(n²) 개선과 P0-3 수정이 들어갈 곳이다.
- `Renderer+Upload.swift`: upload의 대기·연기·복사·게시·승격 (MR:1099-1299).
- `Renderer+HDRPlane.swift`: copyHDRPlane, applyPlaneCopyLocked, dropPlanesLocked, setHDRView (MR:586-658, 985-1093).
- `Renderer+Monitors.swift`: setMultiMonitor, planMonitors, applyServerMonitors, sourceRect, resolve, notifyShown, displayedSize (MR:660-779).
- `Renderer+Draw.swift`: presentationSlotLocked, draw (MR:1317-1517).
- `Renderer+Interpolation.swift`: (MR:472-585) 그리고 frameHistory.
- `Renderer+Diagnostics.swift`: PresentTrace/TraceBox, 훅 3개, copyDisplayedImage (MR:40-83, 1519-1570).

**금지**: 영역별로 락을 따로 두기, upload 안에서 mutex를 잡았다 푸는 경계(MR:1101-1109, 1140, 1191, 1201, 1250)를 옮기기.

### 4.3 naru_stats.c (1092줄)
- `naru_stats_codecs.c`(순수): gfx_slot, slot_name (:57-122).
- `naru_stats_hooks.c`: SurfaceBits/Bitmap/채널 데이터/GFX 래퍼, `g_orig_*`, 코덱 실패 기록, 테스트 손상 주입 (:139-513).
- `naru_stats_describe.c`: transport, udp 판정, audio, security, server 문자열 (:548-834).
- `naru_stats.c`: refresh, timer, init/destroy/post_*, get_stats (:835-1092).
- `send_refresh_if_wanted`(:371-404)는 통계가 아니라 복구 동작이다. **호출 위치는 그대로 두고**(:970) 파일만 `graphics/naru_codec_recovery.c`로 옮긴다.
- **Rust 후보**: refresh의 파생값 계산(kbps, fps, 주 코덱 선택, udp 판정)을 `naru_stats_derive(const counters*, prev*, dt) -> naru_stats` 형태의 순수 함수로 뗀 다음.

### 4.4 FrameInterpolator.swift (1278줄). 하나의 `lock`을 유지한다
- `FrameInterpolator.swift`: 상태(:60-168), 설정 (:170-271).
- `Interp+History.swift`: ingest 3종, takeHistorySlot, clusters, simplify (:272-545).
- `Interp+Level.swift`: activeLevelLocked, noteUnreachable, processingEstimate, adaptLevelLocked (:424-473, 795-819).
- `Interp+Pull.swift`: frame(view:), makeFrameLocked, snapshot, shutdown, drain (:546-662).
- `Interp+Job.swift`: PairJob, run, process, modelFrames, takeOutputSlot (:663-1278).
- InterpolationScheduler는 이미 분리되어 있다. Rust 대상 아님.

---

## 5. 추출 단계 (커밋 단위)

공통 검증은 `swift build && swift test`다. 표의 "검증" 칸에는 그 밖에 더 돌려야 하는 것을 적었다. **R** = 실제 호스트 확인으로, 오케스트레이터만 하고 `Tools/winhost` 규칙을 따른다.

| # | 내용 | 새로 생기는 API | 위험 | 검증 | 병행 |
|---|---|---|---|---|---|
| 1 | **도구 정비만**. `scripts/dev/relink-harnesses.sh`(옮긴 파일 표에서 `build/**` 링크 재생성), `scripts/dev/check-boundaries.sh`, `scripts/dev/harness-smoke.sh`(전 하네스 빌드). 이미 깨진 `build/liveness/input-test/run.sh:5`(`Sources/NaruRDP/naru_input.c` → `input/naru_input.c`, include 경로 추가) 수정 | 없음 | 낮음 | harness-smoke 전부 빌드, input-test 33/33 | 0단계 기준선 작업과 병행 |
| 2 | NaruModel 안에서 **파일만 이동**: `OptimizationSettings`를 `NaruModel/OptimizationSettings.swift`로, `HostTuningRunner`와 `HostTuningFlowKind`(+typealias)를 `NaruModel/HostTuningSeam.swift`로 | typealias | 낮음 | NaruModelTests | 1과 병행 |
| 3 | 타깃 분할 NaruModel → **NaruCore + NaruHostTuning** (`git mv`, Package.swift, import 교체, 테스트 분할 NaruCoreTests/NaruHostTuningTests, 하네스 재링크: optimizer, geom, hostsetup, perf, hdr, multimon onscreen) | 모듈 2개 | 낮음(기계적) | 하네스 smoke, LibraryUI 빌드 | Package.swift 때문에 3·4·9·15는 **직렬** |
| 4 | 이름 변경 NaruRDP → **NaruEngine** (폴더, 타깃, `import` 14곳, Tools, `scripts/bench/build-client.sh:20`, 하네스 Package.swift 경로, liveness/multimon run.sh) | 모듈 이름 | 낮음 | naru-probe를 로컬 서버(`scripts/test-gfx-server.sh 35001 --codec avc420 --udp`)에, `scripts/run-bench.sh` | 직렬 |
| 5 | 값 타입을 **NaruCore로 이동**: RS:9-73(C init은 extension으로 남김), LinkQuality/VideoCodecState → `LinkSample`/`VideoCodecSample`(typealias로 기존 이름 유지), MultiMonitorLayout.swift, MonitorPlan.swift, EngineMonitor/ServerMonitorLayout 값 | 값 타입 | 낮음 | geom 하네스(재링크), multimon chrome | 6~8 시작 전 |
| 6 | **정책 1** (함수 이동만): `DisconnectPolicy`, `NetworkRetryPolicy` + 골든 테스트. SWC가 이를 호출하도록 교체 (SWC:1050-1054, 1090-1094, 1269-1343) | 3.1 #4, #5 | 낮음 | NaruCoreTests, `simulateDisconnectForTest` 하네스 | 9~11과 병행 |
| 7 | **정책 2**: `AdaptiveRetinaPolicy`, `DisplayModePolicy`, `CodecRecoveryPolicy`, `DesiredDisplay`. 중복 `fitCodecLimits` 제거(SWC:1504-1523; 같은 코드인지 diff로 확인 후) | 3.1 #7, #9, #11, #12 | 중간 (시간 상수) | NaruCoreTests 골든, multimon onscreen (`h264SessionForTest`, `modeSwitchCountForTest`) | 9~11과 병행 |
| 8 | **정책 3**: `ConnectionPhaseMachine`. SWC의 setPhase, didConnect 보류 계산, reconnecting 분기를 위임 | 3.1 #2 | 중간 (깜박임 회귀) | 단위 테스트, `overlayStateForTest` 하네스, 로컬 서버 relay2 단절/재연결 | 9~11과 병행 |
| 9 | **NaruRender 타깃 생성**. 먼저 9a 커밋에서 `PresentPacer`를 MDV:859-951에서 별도 파일로 잘라 낸다. 9b에서 Support, Interpolation, MetalRenderer, PresentPacer를 이동하고 `DirtyRect`, `HDRPlaneSource`, `FrameSink`를 도입한다. RS:518-523은 `withMemoryRebound`와 `self`(HDRPlaneSource)로 교체 | 2.4 | 중간 (핫패스 시그니처) | RenderHarness(`build/perf`), interp-harness, hdr present, `uploadWaitStats().inFlightWrites == 0`, run-bench 직결/RTT150 fps가 기준선 ±2 % | 6~8과 병행 (파일 겹침 없음) |
| 10 | MR을 extension 파일로 분할(4.2) + `RegionMath` 추출 + NaruRenderTests (catchUp, boundingBox 골든) | RegionMath | 낮음 | RenderHarness, NaruRenderTests | 6~8, 11과 병행 |
| 11 | FrameInterpolator 분할 (4.4) | 없음 | 낮음 | interp-harness 30→98 fps 재현 | 병행 |
| 12 | `SessionInput` 프로토콜, `MouseButton`, `DesktopViewHost.inputSink` 도입. MDV가 RDPSession 대신 프로토콜을 씀 (MDV:11, 559-593, 736-789) | 2.5 | 낮음 | 키보드/IME 하네스, `inputCountsForTest` | 10~11과 병행 |
| 13 | **SessionController 추출**. 13a CredentialVault + 프롬프트 경로 → 13b HDRStreamState, ClipboardWatcher, LinkMonitor, PreflightRunner → 13c 수명주기, 재연결, ResolutionController, RevealWatcher → 13d MonitorLayoutModel 연결과 Negotiator. 커밋마다 SWC는 `SessionPresenting`을 구현하는 쪽으로 줄어든다 | 2.5, 3.1 #1~#17 | **높음** (순서와 타이밍) | 각 커밋마다 onscreen-checks, naru-probe, relay2 단절/RTT150/손실 2 % 매트릭스 (재연결 0, 카드 깜박임 없음), 13c/13d 후 **R** (클릭 19/19 짝, 리사이즈, Retina, 다중 모니터는 사용자 승인 필요) | 직렬, 한 사람 |
| 14 | SWC 안의 UI 컴포넌트 추출 (3.1 #19~#27). `MonitorWindowOwner`, `HostSetupHost` 도입 | 3.2 | 중간 | multimon onscreen, chrome 하네스, hostsetup onscreen, hdr onscreen | 13 뒤 직렬 |
| 15 | **NaruSessionUI 타깃 생성**. UI 파일을 이동하고 앱 의존성 교체, check-boundaries를 강제(AppKit 허용 목록) | 모듈 | 중간 (하네스 재링크 다수) | harness-smoke, `scripts/make-app.sh`, onscreen-checks, **R** | 직렬 |
| 16 | **C: naru_session.c 분할** (4.1). 판단부를 순수 함수로 떼는 커밋과 파일을 나누는 커밋을 따로 한다 | `naru_reconnect_policy` | 중간 | liveness input-test, multimon engine tests, liveness 배치 스크립트, naru-remote, ASan 빌드 | 4 이후 Swift 작업과 **병행** (C 파일만) |
| 17 | **C: naru_stats.c 분할** (4.3), liveness 판정 순수화 (`naru_liveness_verdict(const lv_inputs*, lv_outputs*)`, naru_liveness.c:788-883) + C 단위 테스트 | 순수 C 함수 | 중간 | HUD 행이 이전과 같은지(같은 서버에서 diff), liveness 배치 | 16 뒤, Swift와 병행 |
| 18 | 문서화와 경계 CI. HANDOFF와 각 노트의 경로 갱신 | 없음 | 낮음 | check-boundaries | 마지막 |
| 19+ | **논리 수정(각각 별도 커밋, 기본 꺼짐이 필요한 것은 스위치 뒤)**: pendingSaves, catchUp O(n²)과 락 밖 계산, P0-3 커버리지, 연기된 마지막 프레임, 마우스 업 경로, 프레임 풀 (기존 경로로 되돌릴 스위치 포함) | — | 항목마다 다름 | 해당 단위 테스트 + run-bench 기준선 + **R** | 15 이후. RegionMath 관련은 10 이후 병행 가능 |

병행 가능한 파일 묶음은 다음 넷이다. 서로 겹치지 않는다.
- {6, 7, 8} → SWC와 NaruCore/SessionPolicy
- {9, 10, 11} → Render/와 RS:509-523
- {12} → MDV 입력부. 단 9a(MDV:859-951)와 같은 파일이라 **9a를 먼저 끝낸다**
- {16, 17} → `Sources/NaruEngine/*.c`

Package.swift를 고치는 3·4·9·15는 직렬로 한다.

---

## 6. 위험 요소와 지금 바꾸지 말 것

**지금 손대지 않는다**
- **MR의 단일 mutex/cond 프로토콜**(upload의 대기 → 연기 → 복사 → 게시, draw의 inFlight 증감, MR:1115-1142, 1444-1455): 덮어쓰기 0을 실측으로 확인한 상태다. 프레임 풀 작업 전에 구조를 바꾸지 않는다.
- **표시 타이밍 경로**(MDV:369-513, PresentPacer): 28 ms 측정의 기준선이다. 파일 이동만 한다.
- `NaruRDP.h`/`naru_callbacks` 시그니처: Tools, 벤치, 하네스가 모두 쓴다.
- `vendor/`와 patches.
- env/UserDefaults 키와 `*ForTest` 훅 이름: 하네스가 쓴다. 이름을 바꾸면 같은 커밋에서 하네스도 고친다.
- `KeyboardTables.escapeHatchKeys` 단언(SessionChromeController:38): 모듈이 나뉘어도 유지한다.
- RDPSession의 `onMain` + `isClosed` 가드와 PromptBox 취소 경로(RS:279-306, 604-667).
- teardown 순서(SWC:814-849).

**위험**
- 하네스 심볼릭 링크 약 40개가 이동할 때마다 깨진다. 1단계 도구 없이 진행하지 않는다.
- 13단계는 타이머를 소유하는 곳이 바뀐다. 타이머를 다시 무장하는 조건(예: SWC:1815-1818은 가림이 풀렸을 때만 재시작)을 정책 테스트로 고정한 뒤에 옮긴다.
- NaruSession 테스트 타깃은 FreeRDP를 링크하므로 느리다. 정책은 반드시 NaruCore에 둔다.

**잠재 버그** (발견만 했고 수정은 19+ 단계에서)
1. **pendingSaves**: 인증 실패 시 `password`만 지우고 `pendingSaves`는 남긴다(SWC:1076). 다음 연결이 성공하면 이전에 대기열에 들어간 (틀린) 암호가 저장된다(SWC:992-994). "기억 안 함"으로 다시 입력해도 마찬가지다.
2. **마우스 업 누락**: `button()`이 down/up 구분 없이 `inputSession == nil`이면 버린다(MDV:585). :586의 "ups always go" 주석과 실제 동작이 다르다. keyUp/flagsChanged도 같다(MDV:749, 754). 정리는 C 쪽 resync(NS:434-441, 1075-1078)에만 기대는데, 이 resync는 엔진 자체 재연결에서만 돈다. 앱의 조용한 재연결(SWC:1971-1983)과 networkRetry 새 세션 경로에서는 돌지 않는다.
3. **오버레이 완료 핸들러**: 페이드아웃 완료가 오지 않을 수 있어 0.4 s 폴백으로 덮고 있다(SWC:896-912). 원인은 아직 모른다(regression-2026-12-17.md). OverlayPresenter는 완료 핸들러가 아니라 자기 타이머로 최종 상태를 정해야 한다.
4. **catchUp O(n²)를 렌더러 mutex 안에서 실행**: 비교 횟수는 stale×mine + mine²이고 mine ≤ 1024이다(MR:1167-1187, 863). 그동안 메인의 draw가 mutex에서 기다린다(MR:1355, 1375).
5. **P0-3**: pending 커버리지가 같은 영역을 다시 칠할 때 중복으로 더해져, 90 % 판정이 일찍 성립한다(MR:1231-1240).
6. **연기된 업로드 뒤 서버가 정지 화면이면 마지막 프레임이 영영 표시되지 않음**: 연기 뒤 재시도를 일으키는 것이 없다(MR:1130-1141).
7. `fitCodecLimits` 사본 두 개(SWC:1504-1523, MultiMonitorLayout.swift:300-310)가 서로 달라질 위험이 있다.
8. 통계 갱신 타이머가 Refresh Rect를 보낸다(naru_stats.c:970, 371-404). 통계 주기를 바꾸면 복구 동작도 바뀐다.
9. `g_orig_*` 원본 포인터가 프로세스 전역이다(naru_stats.c:145-148, 199). 세션마다 원본이 다르면 뒤섞인다.
10. `build/liveness/input-test/run.sh:5`가 이전 경로를 가리켜 지금 깨져 있다. 그래서 33/33 테스트를 재현할 수 없다.
11. `leaveMulti`의 3 s 타이머(SWC:2144-2149)를 저장하지 않아 teardown이나 재진입 때 무효화할 수 없다.
12. 다른 시트가 떠 있으면 인증서·자격 증명 요청을 바로 거부한다(SWC:1144, 1188). 자격 증명 시트 중에 인증서 프롬프트가 오면 연결이 실패한다.
13. `RDPSession.inputCountsForTest`를 릴리스 빌드에서도 마우스 이동마다 갱신한다(RS:333, 343-344).
14. `desiredDisplay()`와 `modeSwitchNeeded`가 `hevcSession`을 거치며 매번 `naru_session_get_stats` 스냅샷 전체를 복사한다(SWC:1498, 1900-1904, RS:427-439).
15. `multiHUDRows`가 행을 만들면서 상태를 바꾼다(SWC:2451-2457). 그래서 `hudModelRowsForTest` 등 HUD를 읽는 것만으로 측정값이 달라진다.
