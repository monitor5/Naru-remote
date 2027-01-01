# Naru — 핸드오프 (2026-12-17 20:25 KST 기준)

Mac용 RDP 클라이언트(Windows App 대체). Swift/AppKit/Metal → C facade(`Sources/NaruEngine`) → 로컬 패치된 FreeRDP 3.34.2(정적 xcframework).
이 문서는 **전체 인덱스**다. 워크스트림별 상세는 같은 폴더의 개별 노트에 있다. 재개할 때는 이 문서 → 해당 노트 순으로 읽는다.

작업 방식(사용자 지시): 오케스트레이터가 Opus 하위 에이전트를 적극 병행. 응답은 한국어. 에이전트는 마일스톤마다 자기 노트를 갱신.

## ▶ 여기부터 (2026-12-17 19:40 KST, 다음 에이전트용)

아래 "이력" 절들(§0~§6)은 시간순 기록이고 일부는 낡았다(§1 표, §2, §6). **현재 상태와 다음 할 일은 이 절이 기준이다.** 규칙은 루트의 `CLAUDE.md`.

### ★ 2026-12-17 22:20 갱신 — Rev.1 출시 목표 (이 블록이 아래 내용보다 우선)
사용자 방침: **Rev.1 출시가 목표.** Rust 리팩토링·대형 구조 분리는 이번에 하지 않는다(검토자 계획서는 사용자가 대화로 전달, P0만 반영). "30 ms 를 통으로 버리는 지연은 용납 불가."

- 엔진: `Frameworks/` = 패치 0001, 0003~0011, 0014(Progressive/RFX 타일 분배), 0015(코덱 오류 계수), 0016(AV1/dav1d, `WITH_GFX_AV1=ON`). 이전 엔진은 `build/xcframework-prev5`. 0012·0013·0017·0018 번호는 비어 있다(liveness·frame-ACK 는 엔진 패치 없이 구현됨).
- 오늘 실제 PC 에서 잡은 회귀 2건과 원인: `regression-2026-12-17.md`(숨은 오버레이가 마우스 뗌을 삼킴 / TCP 대역폭 추정치로 Retina 강등). 회선 판정은 `Sources/NaruCore/LinkPolicy.swift` 한 곳(테스트 `build/optimizer-tests`, 39개).
- 표시 지연(`present-latency.md`): 창 모드 60 Hz 에서 연속 프레임의 커밋→화면이 33 ms 고정이었다. **late-latch(`presentJIT`)와 포인터 즉시 전송을 기본 켜짐으로 변경**(끄기: `NARU_PRESENT_JIT=0` / `defaults write app.naru.Naru NaruLowLatencyPresent -bool NO`, `NARU_INPUT_IMMEDIATE_MOVE=0` / `NaruImmediatePointer`). 실제 PC 실측(오케스트레이터, `NARU_PRESENT_DEBUG=1`): 기본 33.2/34.3 ms → JIT 28.2/34.3 ms(커밋→화면 p50/p95), 1-refresh 간격 비율 98.9 % → 98.8 %(동일). 동기 켠 창 모드의 하한은 도착→화면 평균 T/2+T(60 Hz 25 ms). 그 아래로 가려면 ① 120 Hz 화면 ② 전체 화면 direct-to-display(미측정) ③ `NARU_PRESENT_NOVSYNC`(실험, 앱 안에서는 더 나빴고 tearing 미판정 — 비권장).
- 입력 보호(`liveness.md`, 항상 켜짐): 링 포화 시 뗌을 버리지 않음, 재연결 뒤 눌린 키·버튼 해제. 단위 테스트 `build/liveness/input-test/run.sh` 33/33(오케스트레이터 재실행 확인).
- 기본 꺼짐으로 들어간 것(실제 PC 검증 전): 연결 감시(`NARU_LIVENESS=1`/`NaruLiveness`, 체크리스트 liveness.md §8), 프레임 ACK(`NARU_FRAMEACK`, frame-ack.md §5; Windows 는 StartFrame 시각이 0 이라 auto 가 동작하지 않음 → RTT 상승분 정책 필요).
- GPU 가 읽는 버퍼 덮어쓰기(P0-1): 고침(미룸 → 다음 upload 에 합침). 남은 구멍: 미룬 직후 서버가 정지 화면이면 다음 갱신까지 안 나옴.
- 미완: 90 % 준비 판정의 중복 넓이(P0-3), catchUp O(n²), pendingSaves(P0-4), 프레임버퍼 복사 줄이기, 실제 PC 단계 C(`SelectTransport=2`, UAC 는 사용자) — 자가 시험 스위치가 켜져 있다: 끝나면 `defaults delete app.naru.Naru NaruHostTuningSelfTest`.
- 주의: 앱을 다시 빌드하면 ad-hoc 서명이 바뀌어 키체인 암호 접근 확인 창이 뜬다(사용자만 누를 수 있음; 메인 스레드가 `SecItemCopyMatching` 에서 멈춘 것처럼 보인다).
- 22:45 오케스트레이터 확인(현재 `dist/Naru.app` = 22:15 빌드): 실제 PC 새 기본값 4994 프레임 — 연속 구간 커밋→화면 28.1/34.2 ms, 1-refresh 간격 98.9 %, 클릭 19/19 짝, 리사이즈·재연결 없음. 나쁜 회선(로컬 서버 1080p60 AVC420, TCP, relay2, 20 s 1회씩; 기본 → `NARU_FRAMEACK=auto`): 직결 60.1 / RTT150 48.7 → 60.0 / RTT150+지터40+손실2 % 36.6 → 31.5(auto 가 더 나쁨) / 8 Mbit 60.1 / 2 Mbit 60.0 → 60.0, 전부 재연결 0. 미실행: `scripts/onscreen-checks.sh`, 전체 화면·120 Hz 지연, UDP 나쁜 회선.
- 규칙(재발 방지): 에이전트가 고치는 중인 트리로 사용자용 패키지를 만들지 않는다. 검증 전 기능은 기본 꺼짐. 사용자에게 주기 전에 오케스트레이터가 그 빌드로 실제 PC 에서 클릭·드래그·배율을 확인한다. zsh 는 `$a` 를 단어 분리하지 않는다.

### 위치와 이전
- 프로젝트 전체가 `/Users/gim-uhyeon/Documents/projectfolder/2025-2026/Naru-remote` 로 옮겨졌다(사용자 지시, `mv` 로 전부 이동, 이전 폴더는 비어 있음). 경로에 공백이 없어졌다.
- 이전 뒤 확인(오케스트레이터): `swift build` 통과, 하네스 5개(perf, multimon onscreen, interp, hdr present, naru-remote) 빌드, 로컬 서버 접속(TCP·UDP), RenderHarness 실행(30→98 fps 보간), `scripts/make-app.sh`, 실제 호스트 읽기 전용 프로브(NLA·UDP·AVC444v2) 통과.
- 고친 것: 이전 경로를 가리키던 심볼릭 링크 19개(상대 경로로), `.sh`/`.py`/`.pc` 14개의 절대 경로.
- **남은 함정**: `build/freerdp-*`, `build/json-c`, `build/hevc-work`, `build/perf/tests-build`, `build/audio-tests/server-build` 의 CMake 빌드 트리에는 이전 절대 경로가 남아 있다. 그 트리를 재사용해 cmake/ninja 를 돌리지 말고 새 디렉터리(`FREERDP_BUILD_DIR=build/freerdp-<새이름>`)로 빌드한다. 이미 만들어진 `Frameworks/FreeRDP.xcframework`, `build/deps`(정적 라이브러리), 테스트 서버 바이너리(정적)는 그대로 쓸 수 있다.
- 로컬 테스트 서버는 이전하면서 모두 종료했다(전에 33890, 33950~33957 에 떠 있던 것들). 필요할 때 `scripts/test-server.sh`, `scripts/test-gfx-server.sh`, `build/multimon-tests/phase2b/mm-server.sh` 로 다시 띄운다.
- `build/` 는 `.gitignore` 대상인데 핸드오프 문서·실제 호스트 도구·하네스 소스가 그 안에 있다. `git init` 을 하게 되면(사용자 요청 시에만) 먼저 밖으로 옮기거나 무시 목록에서 뺀다.

### 지금 상태
| 영역 | 상태 |
|---|---|
| 엔진 | FreeRDP 3.34.2 + 패치 0001·0003~0011. `dist/Naru.app` 19:27 빌드(11 MB, ad-hoc 서명) |
| 연결·보안 | NLA(CredSSP)+TLS 1.3, 실제 Windows 11(26300) 확인. 게이트웨이 미검증 |
| 그래픽 | AVC420/AVC444v2 하드웨어 디코드 + Metal 후처리, HEVC 4:2:0/4:4:4 디코드(로컬 서버로 8K 까지 확인), ClearCodec/Progressive 폴백 |
| 해상도 | H.264 는 모니터당 4096×2304 까지. 넘으면 기본은 원 해상도(H.264 아님), 옵션 "H.264 우선"은 줄여서 확대 표시 |
| 전송 | UDP(RDP-UDP2) 동작 확인. **기본값은 꺼짐**(아래 "오늘 바뀐 결정") |
| 표시 | 60/120 Hz, 적응형 Retina, 프레임 보간(VT 저지연 + 정수 이동 경로), HDR 표시(합성 스트림으로만 확인), 다중 모니터(창·전체 화면·모든 디스플레이, 실제 호스트 2대·3대 확인) |
| 입출력 | 키보드·한글 IME 모드, 클립보드(지연 제공), AAC/PCM 오디오, 드라이브·USB 리다이렉션 |
| 검증 도구 | `scripts/onscreen-checks.sh`(화면), `Tools/winhost/*.sh`(실제 호스트), ASan 빌드(`--sanitize=address`), `build/research-engine/`(나쁜 망 중계기·행렬), `build/research-codec/`(VT 한계 프로브, 로컬 HEVC 서버) |

사용자 쪽 확인이 아직 필요한 것: 앱에서 암호 입력·키체인, 실제 한글 입력, 탐색기·Office 복사·붙여넣기, 세로 모니터·실제 케이블 분리, 게이트웨이, 잠자기/깨어나기·Wi-Fi 전환.

### 사용자의 최신 방침 (2026-12-17 저녁)
- "글자 색 경계가 약간 뭉개지는 것은 이해할 수 있다. 다만 그것보다 렉먹고 튕기는 게 더 싫다." → **끊기지 않음·부드러움 > 선명도.**
- "안정적이고, 가벼운, 나루에 앉아도 쓸 수 있는" → 나쁜 회선에서도 쓸 수 있어야 한다.
- "AV1, H.265 전부 대응하면 좋겠군."
- 연구는 코드 교체보다 평가가 먼저. 이번 세션은 연구와 문서까지 하고 넘긴다.
- "RDP 접속 시, RDP 설정 최적화도 우리가 해주면 안되겠는가? … 사용자(피 리모트 디바이스) 사양에 따라 RDP 세션 최적화해주는 기능도 설정에 있으면 좋겠다. 하드웨어 가속, 60프레임 등등" → 이어서 "지금은 문서만 만들라". 구현은 시작하지 않았다.

### 연구 문서 (이번 세션 산출)
- `research-engine-roadmap.md` — 끊김·렉·가벼움. 측정 포함(무응답 연결, 재연결 정지, UDP 소멸, 손실·대역 행렬). **먼저 읽을 것.**
- `research-codec-roadmap.md` — HEVC/AV1, 코덱 실패 처리, 실제 호스트 HEVC 실험 절차.
- `design-host-setup.md` — 원격 PC 설정 도우미 설계(앱이 접속 대상 Windows의 설정을 진단·적용·원복). 오늘 손으로 한 HEVC 활성화 절차가 원형.
- `design-rdp-optimizer.md` — 원격 PC 사양에 맞춘 RDP 세션 최적화 설계(설정 화면, 사양별 권장 규칙, Naru 쪽 자동 조정). 사용자 지시로 문서만 작성, 구현 전. 명령 실행·원복 방식은 `design-host-setup.md` 를 따른다.
- `research-rust.md` — Rust 적용 범위(속도·메모리 이득 거의 없음, 안전성 목적만) + Rust 없이 가능한 개선 A~K.
- `research-codecs.md` — H.264 이상 코덱의 출처 조사(FreeRDP 이슈 #13833, Microsoft AVD 문서).

핵심 발견(오케스트레이터가 로그·코드로 대조한 것):
1. **반쯤 죽은 TCP 는 "연결됨"인 채 영원히 멈춘다**(0 fps 로 39 s 이상, 재연결 없음). FreeRDP 는 heartbeat 지원을 광고하지만 콜백이 비어 있다(`heartbeat.c:47`). `Sources/` 에 `NWPathMonitor`·잠자기 처리 없음(grep 0건).
2. **재연결 시도 하나가 144 s 동안 끝나지 않은 측정**이 있다(시도별 마감 없음).
3. **코덱·그래픽 채널 오류는 세션을 끊지 않고 GFX 채널만 닫는다** → 연결은 살아 있는데 화면이 멈춘다(`rdpgfx_main.c:2774-2782` → `drdynvc_main.c:1985-1986`). 앱은 이를 감지하지 못한다(`naru_stats.c:364-370`).
4. **이 Mac 의 H.264 하드웨어 디코더도 4096×2304 가 한계**(4112×2582 에서 -12911), **HEVC 는 8192×4320 까지 하드웨어**(`build/research-codec/vtprobe.log`). 4096 을 넘는 화면에서 하드웨어로 쓸 수 있는 영상 코덱은 HEVC 뿐이다. Windows 가 그 크기에서 HEVC 를 보내는지는 실제 호스트 실험으로만 알 수 있다.
5. UDP: 경로가 세션 중에 죽으면 16.5 s 화면 정지 후 재연결, UDP 를 제공하지 않는 FreeRDP 계열 서버에는 접속이 3.07 s 늦다(TCP 전용은 0.08 s). 테스트 벤치에서는 손실 5 % 에서 UDP 가 TCP 모형보다 나빴다(37.6 fps·정지 11회 대 56.8 fps·0회; TCP 모형은 낙관적, 실제 Windows 의 UDP 는 미측정).
6. 앱의 "AVC420" 설정은 실제로는 AVC444v2 가 온다(caps 10.x 에서 AVC444 만 거부할 방법이 없음, `rdpgfx_main.c:491-499`). caps 를 8.1 로 걸러야 한다.
7. Progressive/RemoteFX 타일 스레드 풀의 잠금 경합(패치 0004 가 H.264 에서 고친 것과 같은 병목).
8. AV1: 디코드 코드는 vendor 트리에 이미 있다(`av1.c`, `av1_videotoolbox.c`). 빌드에서 꺼져 있고 dav1d/libaom 이 있어야 켜진다(dav1d 는 meson 필요, 미설치). 이 Mac(M1 Max)은 AV1 하드웨어 디코드 없음. Windows 는 AV1 을 보내지 않는다.

### 실제 호스트 HEVC 실험 — 완료 (19:44~19:52, 사용자 승인 "허용한다")
- 레지스트리 값 2개(`AllowReverseConnectGraphicsCaps=1`, `HEVCModePreferred=1`)를 넣자 **재시작 없이** 다음 연결부터 HEVC 4:2:0(capset 11.2, 하드웨어 디코드).
- **4112×2582 원 해상도에서 HEVC 유지(64 fps)**, 세션 중 1080p → 4112×2582 전환도 세션 유지. 즉 이 호스트에서는 4096×2304 벽이 HEVC 로 풀린다.
- 1080p 에서는 HEVC 가 AVC444v2 보다 비트를 약 40 % 더 썼고 fps 는 비슷했다(75.0 대 72.8). `HEVC:off` 로 붙으면 AVC444v2 가 온다.
- 값은 호스트에 **설정된 채**이고, 사용자가 유지하기로 결정했다("그대로 둔다"). 사용자가 요청하지 않는 한 지우지 않는다. 원복 명령과 측정표: `Tools/winhost/README.md` 마지막 절, 해석: `research-codec-roadmap.md` §2.5.
- 사용자의 추가 요청: "원격 설정 또한 우리 앱에서 피 리모트 디바이스를 설정해줄 수 있도록 개발할 문서를 작성하라. 먼저 해보고 문서를 만들어두면 되겠다." → `design-host-setup.md` (원격 PC 설정 도우미 설계).
- 아래 표의 9번은 끝났고, 10번(HEVC 크기 정책)이 앞당겨진다. 다중 모니터 + HEVC 는 아직 안 쟀다(별도 승인).

### 오늘 바뀐 결정 — UDP 기본값
17:40 에 새 연결의 UDP 기본값을 켰다가, 위 5번 측정이 나와 19:27 에 **다시 꺼짐으로 되돌렸다**(`ConnectionProfile.swift` 주석 참조). 토글은 그대로 있고 켜면 동작한다. 엔진 WP4(UDP 정지 시 빠른 TCP 강등)·WP5(3 s 정지 제거)를 끝내고 실제 호스트에서 손실 조건을 잰 뒤 기본값을 다시 정한다. §0g 의 "UDP 기본값을 켜짐으로 변경"은 이 결정으로 대체됐다.

### 다음 할 일 (안정성 우선, 두 로드맵을 합친 순서)
패치 번호는 겹치지 않게 다음처럼 쓴다: **0012** rdpgfx 관용 처리, **0013** 멀티트랜스포트 3 s 정지 제거, **0014** Progressive/RFX 타일 dispatch.

| 순서 | 일 | 출처 | 승인 |
|---|---|---|---|
| 0 | 나쁜 망 시험대를 `scripts/bench/` 로 편입(`build/research-engine/relay2.py`, `stall-test.sh`, `impair_matrix.py`) | 엔진 WP0 | — |
| 1 | 생존 감시: 수신 무음 ≈8 s → 재연결 전환, heartbeat 콜백 | 엔진 WP1 | — |
| 2 | 재연결 시도별 20 s 마감 + 자체 재연결 루프 | 엔진 WP2 | — |
| 3 | 화면 정지 감지(GFX 채널 닫힘·디코드 실패 연속) + 오류 주입 테스트 서버 | 코덱 WP1 | — |
| 4 | 폴백 사다리: 다시 그리기 요청 → 조용한 재연결 → 문제 코덱 끄고 재연결(호스트별 기억) | 코덱 WP2 | — |
| 5 | 패치 0012: 모르는 그래픽 명령은 건너뛰고 채널을 닫지 않음 | 코덱 WP3 | 엔진 재빌드 |
| 6 | 망 변경·잠자기 인지 재연결(`NWPathMonitor`, 깨어나면 즉시 재시도, 망이 없으면 포기하지 않고 대기) | 엔진 WP3 | 실기 시험은 사용자 |
| 7 | UDP 정지 시 3~8 s 안에 TCP 로 재연결 + 패치 0013 → 그 뒤 UDP 기본값 재결정 | 엔진 WP4·WP5 | 기본값은 사용자 |
| 8 | 코덱 모드(자동 / 부드러움 우선 / 선명한 글자 우선) + "AVC420" 실효화 | 코덱 WP4, 엔진 WP7 | — |
| 9 | ~~실제 호스트 HEVC 실험~~ **완료**(위 절). 남은 것: 다중 모니터 + HEVC 측정 | 코덱 WP5(§2.5) | 다중 모니터는 **필요** |
| 10 | HEVC 세션의 크기 정책(4096 벽 재연결 생략) — 9번 결과에 따라 | 코덱 WP6 | — |
| 10b | 원격 PC 설정 도우미 H1~H7 (수동 진단·카탈로그부터, 쓰기 시험은 승인 필요) | design-host-setup.md §7 | 쓰기 시험은 **필요** |
| 10c | 사양 기반 RDP 최적화 O1~O6 (Naru 쪽 기준 4종과 수동 진단부터) | design-rdp-optimizer.md §7 | 원격 PC 쓰기(O5)는 **필요** |
| 11 | 높은 RTT 의 프레임 ACK 흐름 제어 | 엔진 WP6 | 실기 시험 |
| 12 | 가벼움: 패치 0014, 복사 줄이기(D 부터), 보간 메모리(F→E), 숨김·유휴 타이머 | 엔진 WP8~11, research-rust §5 | — |
| 13 | 소크 시험(8시간, 잠자기 10회, 망 끊김 30회, 끊김 0회) | 엔진 WP12 | 실기는 사용자 |
| 보류 | AV1(dav1d 빌드에 meson 필요, Windows 호스트에는 이득 없음), Windows HEVC 덤프 재생(외부 파일 내려받기), Rust 시제품(클립보드 변환) | 코덱 §3·WP7, research-rust §4 | **필요**(설치·내려받기) |

### 실제 호스트 메모
- 마지막 상태: 1920×1080, 테스트 콘솔 없음. 사용자의 ChatGPT 입력창에 "ㅠ" 한 글자가 있다(출처 불명, 건드리지 않음).
- 다중 모니터 접속과 설정 변경은 매번 사용자 승인. HEVC 실험(9번)은 승인받아 끝냈고, 레지스트리 값 2개가 호스트에 남아 있다.

---

# 이력 (시간순, 참고용)

## 0. 갱신 (2026-12-17 08:15 KST, 원래 오케스트레이터 세션이 재개)

- **엔진 교체 완료**: 패치 0001·0003–0006 전체로 재빌드(`build/xcframework-all`) → `Frameworks/` 교체(이전 것은 `build/xcframework-prev2/`). `.build` 삭제 후 전체 `swift build` 통과. naru-probe로 로컬 서버 재확인: NLA 성공/틀린 암호 실패, AVC444v2·AVC420 hw 디코딩, UDP(RDP-UDP2). §3의 "0005 없는 엔진" 위험은 해소.
- **실제 Windows 11 호스트 확보**: 사용자가 Tailscale 전용 주소의 실기 환경을 제공. 접속 정보·규칙·검증 결과는 `Tools/winhost/README.md`, `winhost.env`(암호는 문서/대화에 쓰지 말 것), 실행은 `Tools/winhost/probe.sh`(LOCK으로 한 번에 한 세션). 확인됨: NLA+TLS1.3 0.13초, GFX 10.7 AVC444v2 hw, 동적 해상도 54ms, UDP 터널로 그래픽 수신, rdpdr/cliprdr/rdpsnd 채널 성립. HEVC는 이 호스트가 제안하지 않음. 모션 프레임 페이싱·Windows 쪽에서 본 드라이브/붙여넣기/소리는 아직.
- **진행 중인 Opus 에이전트 5개**(08:05–08:10 시작, 각자 노트 갱신):
  1. 렌더러 트랙 — 성능/GPU 마무리 → 보간 연결 (perf.md, interpolation.md). `MetalRenderer.swift`, `MetalDesktopView.swift`, `Interpolation/` 소유.
  2. 창 트랙 — 탈출 UI 연결 + 단일 모니터 테두리 없는 전체 화면 + 접속 전 알림/권한 + F15 테스트 (chrome.md). `SessionWindowController.swift`, `SessionChrome/`, `RDPSession.swift` 소유.
  3. 멀티 모니터 2a — C API(`naru_monitors.c`)·수용 판정·테스트 서버 검증, 2b 계획 (multimon.md).
  4. 압축 오디오 — AudioToolbox AAC dsp 패치(다음 번호), 스테이징 엔진 `build/xcframework-audio` (audio.md).
  5. 클립보드 강화 — 붙여넣기 UI 멈춤 제거(사전 가져오기), 다중 세션 소유권, 재연결·실제 앱 경로 (clipboard.md).
- **그 다음**(위가 끝난 뒤): 멀티 모니터 2b(창·렌더러), 색/HDR P1–P2(hdr.md), 엔진 재병합(오디오·기타 신규 패치), 앱 재패키징, 실기 Windows에서 GUI 앱 전체 검증.
- 소스 스냅샷: `build/snapshots/src-1217-0802.tgz`(엔진 교체 직후, 에이전트 투입 전).

## 0b. 갱신 (2026-12-17 08:50 KST)

- **완료된 트랙**: 렌더러(성능/GPU 기본값·보간 연결·번쩍임 수정, perf.md DONE), 창(탈출 UI·테두리 없는 전체 화면·접속 전 알림·재연결 깜빡임 제거, chrome.md), 멀티 모니터 2a(C API `naru_monitors.c`, 실기 검증, multimon.md §13), 압축 오디오(패치 0008, audio.md).
- **엔진**: `Frameworks/` = 패치 0001·0003–0009 (`build/xcframework-all2`; 이전 것은 `build/xcframework-prev3`). 0007 = Display Control 모니터 수 헤더 수정, 0008 = AudioToolbox AAC, 0009 = 오디오 형식 이벤트(HUD Audio 행). 파사드에 오디오 통계 diff 적용됨.
- **오케스트레이터가 직접 고친 것**: 재연결 폭주 방지(`naru_thread_main`, 2/4/8초 후 포기, `naru_disconnect_info.unstable`), 새 프레임버퍼 0으로 초기화(`naru_announce_desktop`), 앱 "세션" 메뉴(`Sources/Naru/main.swift` + `Sources/NaruSession/SessionMenu.swift`), `scripts/make-app.sh`의 libusb 번들 누락(pipefail + grep -q) 수정, 테스트 도구 `naru-remote`(`Tools/winhost/remote.sh`).
- **패키징**: `dist/Naru.app` 10MB, 08:47 빌드(새 엔진, libusb 포함). 실행 확인(라이브러리 창)만 함.
- **실기 Windows 추가 결과**: DWMFRAMEINTERVAL=15가 이미 설정돼 있음(변경 안 함), 모션 시 82–92fps 수신. 세션 창 실측(1080p AVC444v2 UDP): 120Hz 보간 끔 65fps / 자동 98fps(생성 프레임 79% 제때, +19ms), 60Hz 58fps. 4112×2582 리사이즈는 Windows가 ERRINFO_GRAPHICS_SUBSYSTEM_FAILED로 끊음 → 창 트랙이 H.264 한계(폭 ≤4096, ≤36,864 매크로블록) 안으로 제한. 3대 이상 비일렬 배치의 라이브 변경은 Windows가 무시(접속 시 배치는 수용). AAC 96kbit/s 협상·디코딩 확인.
- **실기 사용 규칙 변경**: 에이전트는 입력 금지(읽기 전용). 멀티 모니터 2a 에이전트의 Win+R 스크립트 입력 5회 중 3회의 행방 불명 사고 때문(사후 스크린샷상 사용자 앱 변화 없음). 입력이 필요하면 오케스트레이터가 스크린샷 확인 후 단계별로 수행.
- **진행 중인 Opus 에이전트 4개**: 멀티 모니터 2b(세션 Swift 파일 전부 소유), 색·HDR P1(엔진 패치 다음 번호 + `naru_colour.c` + 프로필 설정), 보간 보완(`Interpolation/**`, 실기용 `build/perf/winhost-render2.sh` 준비 예정), 클립보드 강화.
- **남은 것**: 위 4개 결과 검증·엔진 재병합, HDR 렌더러 단계(P2), 오디오 "무압축" 옵션(선택), 최종 패키징과 GUI 앱 실기 검증(사용자 직접: 암호 입력·Keychain, 한글 입력, 실제 붙여넣기).

## 0c. 갱신 (2026-12-17 09:30 KST)

- **엔진**: `Frameworks/` = 패치 0001·0003–0011 (`build/xcframework-all3`; 직전 것은 `build/xcframework-prev4`). 0010 = cliprdr 파일 도우미 세션별 상태, 0011 = VideoToolbox 색 메타데이터·10비트/PQ→SDR 변환. `scripts/build-freerdp.sh`의 패치 글롭이 `000*`라 0010 이상이 빠지던 버그는 색 에이전트가 고침. 로컬(NLA·UDP)·실기 재확인 완료. `dist/Naru.app` 재패키징(09:30).
- **완료**: 클립보드 강화(clipboard.md — 붙여넣기 UI 멈춤 제거, 다중 세션, `naru_clipboard_link_down` 훅 적용), 보간 보완(interpolation.md §7 — 정수 이동 경로·제자리 변경 생략·자동 정책; 화면 검증은 화면 잠금으로 미실시), 색·HDR 엔진/파사드/프로필(hdr.md — `naru_colour.c`, `DisplaySettings.hdr`; 렌더러 단계 P2는 §3.3 명세만).
- **H.264 크기 한계(실기 확정, `Tools/winhost/README.md` 표)**: Windows는 접속 시점 크기로 H.264 여부를 정함(폭 ≤4096, ≤36,864 MB). 한계 밖으로의 라이브 리사이즈는 서버 그래픽 오류. → `display.largeDesktopPolicy`(기본 원 해상도) 추가, 세션 쪽 "한계를 넘으면 그 크기로 재접속" 구현은 멀티 모니터 2b 에이전트에 요청됨.
- **진행 중**: 멀티 모니터 2b(세션 Swift 전부 소유; 위 재접속 전환·보간 HUD 호출부 포함). 09:13부터 Mac 화면이 잠겨 화면 검증은 `build/multimon-tests/onscreen/run-all.sh`(작성 요청됨), `scripts/bench/render/interp-local.sh all`, `build/perf/winhost-render2.sh 5`(실기, interpolation.md §7l의 콘솔을 먼저 띄울 것)로 미뤄 둠.
- **남은 것**: 2b 결과 검증, HDR 렌더러 단계(P2, hdr.md §3.3), 화면 검증 일괄 실행(사용자가 잠금 해제 후), 오디오 "무압축" 옵션(선택), GUI 앱 실기 검증(암호 입력·Keychain·한글 입력·실제 붙여넣기).

## 0d. 갱신 (2026-12-17 10:15 KST, HDR 렌더러·모든 디스플레이 에이전트)

- **HDR 표시(P2) 구현**: 뷰마다 자기 화면의 EDR 여유로 결정, PQ/BT.2100 `rgb10a2Unorm` 레이어 + EDR 메타데이터(SDR 흰색 203 nits), HDR 평면 텍스처는 HDR 뷰가 있을 때만 슬롯과 같이 이중 버퍼, 수동 바이리니어 합성, HDR 동안 보간 끔, HUD "Colour"/"HDR display" 행, `HDRMode.presentationAvailable = true`. 화면 밖 검증 31/31(합성 PQ/HLG/광색역 스트림 → 실제 엔진·파사드·렌더러·뷰, float64 기준 대비 최대 1 PQ 코드, 패치 ΔE ITP ≤ 0.6), **8비트 SDR 경로는 변경 전후 드로어블 해시 동일**. hdr.md §3.6·§6.7.
- **"모든 디스플레이" 모드(`MonitorMode.all`)**: 연결된 디스플레이마다 테두리 없는 전체 화면 모니터 하나, 주 모니터 = 세션 창이 있던 디스플레이(없으면 내장), 핫플러그 추가/제거, ⌃⌥⌘D/⌃⌥⌘F 동작, 편집기에 항목·읽기 전용 배치도. 단위 테스트 52/52, 로컬 종단 29/29(숨긴 창), 기존 windowed 22/22. multimon.md §15.
- **무압축 오디오** 옵션(장치 및 오디오 탭, 기본 끔): `/sound:sys:mac,format:1`(+ 마이크). 인자 단위 테스트 포함.
- **화면 검증 대기(잠금 해제 후)**: `build/hdr-tests/onscreen/run.sh`(약 25초, 작은 창, 밝은 HDR 패치 있음), `build/multimon-tests/onscreen/run-all.sh`(약 3.5분, 끝에 `all-displays` 추가).
- 오프스크린 재실행: `build/hdr-tests/present/run.sh`, `cd build/multimon-tests/geom && swift test --scratch-path ../../../.build-mm-geom`.

## 0e. 갱신 (2026-12-17 10:05 KST) — 모든 에이전트 종료, 화면 검증만 대기

- **구현 완료(오프스크린 검증)**: 멀티 모니터 2b(multimon.md §14), "모든 디스플레이" 모드(§15), HDR 표시(hdr.md §3.6/§6.7), 무압축 오디오 옵션, 원 해상도 유지용 표시 모드 재접속(`display.largeDesktopPolicy`, 기본 원 해상도). 실행 중인 에이전트 없음.
- **패키지**: `dist/Naru.app` 11MB, 10:03 빌드, 엔진 = 패치 0001·0003–0011. 실행(라이브러리 창)과 프로브 접속(로컬 UDP/AVC444, 실기 NLA+UDP+AVC444v2)만 확인.
- **`HDRMode.presentationAvailable = false`로 되돌려 둠**: HDR 경로 자체는 동작하지만 실제 XDR 패널 검증 전이라 설정 설명문이 약속하지 않게 함. `build/hdr-tests/onscreen/run.sh` 통과 후 true로.
- **화면 잠금(09:13~)으로 미실시 — 한 번에 실행**: `scripts/onscreen-checks.sh [--with-real-host]` (≈6분; 멀티 모니터 창, 보간 로컬, HDR XDR, 선택: 실기 원 해상도 전환 `Tools/winhost/onscreen-realhost.sh`). 실기 보간 재측정은 interpolation.md §7l의 콘솔을 먼저 띄운 뒤 `build/perf/winhost-render2.sh 5`.
- **사용자가 직접 확인해야 하는 것**: GUI 앱 암호 입력·Keychain 저장, 실제 한글 입력(한/영 키, Mac 입력기 모드), 실제 앱 간 복사·붙여넣기(탐색기·Office), 3대 디스플레이·세로 화면·실제 케이블 분리, 게이트웨이.
- **알려진 한계**: 멀티 모니터 표시 중 보간 꺼짐; 3대 이상 비일렬 배치의 라이브 변경은 재접속; HDR는 합성 스트림으로만 검증(HDR을 보내는 RDP 서버 없음); USB는 macOS 드라이버가 없는 장치만; UDP가 세션 중 끊기면 재연결(세션 내 TCP 폴백 없음).

## 0f. 갱신 (2026-12-17 17:30 KST) — 실제 화면 검증 완료 (오케스트레이터가 직접 실행)

화면 잠금 해제 후 `scripts/onscreen-checks.sh --with-real-host` + 개별 재실행. 디스플레이: 내장 XDR 120 Hz + 4K 60 Hz 외장 2대(27USD35, MSI MP273U).

- **스크립트 수정**: 멀티 모니터·HDR 스크립트의 잠금 판정이 `/usr/bin/python3`(Quartz 모듈 없음)이라 항상 "잠김"으로 나왔다 → `scripts/screen-locked.sh`(swift) 로 통일. `onscreen-checks.sh` 로그 파일 이름 충돌도 수정.
- **멀티 모니터** (`build/multimon-tests/onscreen/logs/`): windowed 22/22, windowed-fps 22/22, windowed-swap 22/22(테스트 버그 수정 후: swap 에서는 외장 디스플레이 창이 주 창인데 모니터 창을 검사하고 있었다), flap 2/2, h264 5/5, fullscreen 4/4, fullscreen-notch 4/4, all-displays 8/8 (디스플레이 3대에 창 3개, 7680×4742).
  - 화면별 fps 분리(120/60)는 **확인 못 함**: 테스트 서버(Progressive 소프트웨어 인코딩)가 1080p 전체 움직임에서 2코어를 다 쓰고 30 fps, 다중 모니터 크기에서는 36~43 fps / 전체 화면 4~5 fps 밖에 못 낸다. 두 창 모두 소스 속도를 따라갔다. 실제 Windows 다중 모니터는 미검증(사용자 데스크톱 재배치가 필요해 묻고 진행할 것).
- **HDR** (`build/hdr-tests/onscreen/run.log`): 6/6. XDR 에서 EDR 헤드룸 4.98 부여, 표시된 드로어블이 기준과 PQ 1코드 이내, 외장(헤드룸 없음)으로 옮기면 SDR 레이어, 돌아오면 다시 HDR. → `HDRMode.presentationAvailable = true`.
- **보간, 로컬** (`build/perf/render/interp-*.txt`): 정확성 UNEXPLAINED 0 / outside 0 / noncopy 0, 실프레임 불일치 0. 30→120 Hz 104 fps, 30→60 Hz 58~59 fps, 60→120 Hz 102~116 fps.
  - **버그 발견·수정**: 보간을 껐다 켜면 보간기가 새로 만들어지고 첫(차가운) 쌍의 59 ms 가 처리 시간 추정의 시드가 된다. 60 Hz 화면에서는 그 추정으로 계획 지연이 `maxRealFrameDelay`(100 ms)를 넘어 모든 쌍이 "busy(unreachable)"로 빠지고, 작업이 안 돌아 추정이 영영 안 고쳐졌다(16 s 동안 생성 0). 수정(`FrameInterpolator.swift`): 새 추정의 처음 3표본은 소스 간격의 절반으로 제한, unreachable 이 8쌍 이어지면 추정을 버리고 한 단계 작은 처리 크기로 재시도(실패가 이어지면 재시도 간격 2배, 최대 240쌍). 수정 후 같은 순서에서 57.8 fps. 헤드리스 회귀(timing 7구성, exact, resize, cycles 60) 통과.
- **보간, 실제 Windows** (`build/perf/render/winhost2.txt`, 1080p UDP AVC444v2, 소스 63~66 fps): 정확성 UNEXPLAINED 0 / outside 0 / 실프레임 불일치 0(이전의 정적 픽셀 652,173개 불일치 해소). off 58 fps, auto 65~66 fps(+4 ms), x2 75~76 fps(+12 ms), 60 Hz auto 는 보간 없음. 콘솔 스크롤은 절반 이상이 "in-place change"로 분류돼 이득이 작다 — 이 호스트는 이미 65 fps 를 보내므로 보간의 쓸모는 30 fps 이하 서버 쪽이다.
- **실제 Windows 원 해상도 전환** (`Tools/winhost/onscreen-realhost.sh`): 5/5. 4096 px 초과 → 재연결 1회로 4112 폭 그대로(H.264 아님), 작아지면 1 s 뒤 H.264 세션으로 복귀, 오버레이 없이 connected 유지.
- `dist/Naru.app` 17:24 재패키징(보간 수정 + HDR 문구). 실행 확인, 로컬 UDP·AVC444v2 프로브 통과.
- 호스트 메모: 테스트 콘솔은 스스로 닫혔다. 사용자의 ChatGPT 입력창에 "ㅠ" 한 글자가 있다(오늘 내 입력 이전 캡처에도 있었음, 출처 불명 — 사용자에게 알림).

## 0g. 갱신 (2026-12-17 17:45 KST) — 실제 Windows 다중 모니터 전체 화면 (사용자 승인 후 실행)

`Tools/winhost/onscreen-multimon.sh <초> <모드…>` (모드: `two`, `all`, 쉼표 옵션 `tcp`, `h264`; MMTest `realhost` 시나리오, 입력 없음, 창은 alpha 0.3, 끝나면 1920×1080 복원). 내용물은 오케스트레이터가 Win+R 로 띄운 스크롤 콘솔(주 모니터에만 있음). 로그 `Tools/winhost/logs/onscreen-multimon-*.log`.

| 구성 | 서버가 적용한 레이아웃 | 코덱 / 전송 | 정상 상태(주 모니터, 120 Hz) |
|---|---|---|---|
| 내장+외장 1, 원 해상도 | 4112×4742, 2대 | ClearCodec / UDP | 32~42 updates/s, 전부 표시, CPU 15~37 % |
| 3대 전부, 원 해상도 | 7680×4742, 3대 | ClearCodec / UDP | 36~48 updates/s |
| 내장+외장 1, 원 해상도, TCP | 4112×4742 | ClearCodec / TCP | 37~45 updates/s |
| 내장+외장 1, H.264 우선 | 3856×4582 (내장 3856×2422) | AVC444v2 / UDP | 66~76 fps 표시, 디코드 4.2 ms, CPU 50~58 % |
| 3대 전부, H.264 우선 | 7680×4582 | AVC444v2 / UDP | 76~78 fps 표시 |

- 원 해상도(기본)에서는 내장 화면이 4096×2304 를 넘어 세션 전체가 H.264 를 못 쓴다(HUD 가 그렇게 표시). 텍스트는 문제없지만 영상은 "H.264 우선"이 낫다.
- 접속 직후 4~5초는 갱신이 적다(전체 화면 초기 전송). 그 뒤 위 수치.
- 변화가 없는 모니터의 창은 0 fps(필요할 때만 그림). 외장 60 Hz 쪽에 움직이는 내용을 둔 측정은 못 했다(창을 옮기는 입력이 필요).
- (19:27 되돌림 — "여기부터" 절의 "오늘 바뀐 결정" 참조) **UDP 기본값을 켜짐으로 변경**(`PerformanceSettings.udpTransport = true`, 없는 값 디코드도 true): 새 연결이 TCP 로만 붙는 것을 이 시험에서 발견. 실패하면 TCP 로 남는다.
- HUD "Received" 가 UDP 터널 바이트를 빼고 있어 14 KB 로 나오던 것 수정(`bytes_in + udp_bytes_in`).
- `dist/Naru.app` 17:40 재패키징.

## 0h. 갱신 (2026-12-17 18:50 KST) — 크래시 리포트 분류와 메모리 검사

사용자가 `renderbench-after` 크래시 리포트(06:57, "BUG IN CLIENT OF LIBMALLOC: memory corruption of free block", `MetalRenderer.draw` 안의 할당에서 감지)를 붙여 문제 여부를 물음. `~/Library/Logs/DiagnosticReports` 의 관련 리포트 전부 분류:

- `renderbench-after` ×4 (06:57:55~06:58:00): 이전 세션 성능 에이전트의 임시 벤치(`/private/tmp/claude-501/s/040464070820/scratchpad/perf/render/`)와 그때 작업 중이던 렌더러 변형본. 06:59 부터 같은 벤치가 완주(`render2.txt`, `render3.txt`). 변형본은 07:01 에 덮어써져 정확한 원인 줄은 복원 불가.
- 현재 코드 확인: AddressSanitizer 빌드(`build/perf/harness/.build-asan`, `build/multimon-tests/onscreen/.build-asan`; `swift build --sanitize=address`)로 실제 세션 창 실행 — RenderHarness 4구성(1080p GPU 경로 off/auto/x2+exact, CPU 경로, cycles 6, 2560×1600 Progressive), MMTest 7시나리오(windowed, swap, h264, fullscreen, notch, all-displays, flap[절단 7 s]) → ASan 리포트 0, 전부 exit 0. (flap 은 절단 3 s 에서는 ASan 빌드가 느려 접속을 못 끝냄 — 타이밍 문제.) `ASAN_OPTIONS` 의 `log_path` 는 공백 없는 경로여야 한다.
- `naru-probe` 06:47 SIGSEGV (`udev_free` ← `udev_init`): 패치 0006 에서 수정됨(usb.md §5).
- `freerdp-shadow-cli` ×5 (09:05~09:31) SIGSEGV `rfx_encode_rgb`: 테스트 서버의 RemoteFX 인코더. 앱에 들어가지 않는 코드, 미조사.
- `naru-probe` 08:21(`checkPointer` 단언), `interp-harness` ×26(인자 강제 언래핑; 17:24 의 6건은 zsh 에서 `$a` 가 단어 분리되지 않아 생긴 오케스트레이터 실수 → `${=a}`): 테스트 도구 쪽.

## 0i. 갱신 (2026-12-17 19:05 KST) — 정성 평가 2건 (코드 변경 없음) + 세션 폴더 이동

사용자 요청: "Rust 로 개선할 수 있는 영역, 메모리·성능 개선, H.264 이상 코덱 패치 — 당장 코드 교체가 아니라 정성평가". Opus 하위 에이전트 2개가 작성, 오케스트레이터가 핵심 근거를 대조.

- `docs/handoff/research-rust.md`: Rust 의 언어 효과는 속도·메모리에 거의 0, 실익은 서버 바이트를 파싱하는 코드의 메모리 안전성. Rust 없이 가능한 개선 목록 A~K(§5)가 실질 이득 — A: Progressive/RemoteFX 타일 스레드 풀 잠금 경합(패치 0004 와 같은 병목), B~D: 프레임당 3~4회 복사 축소, E~G: 보간·리사이즈 버퍼.
  - 대조: `prog.sample`(스크래치패드 rust/) 에서 작업자 스레드 1577 표본 중 543 이 `CountdownEvent_Signal`, 실제 타일 작업 10; GFX 스레드는 `progressive_decompress` 안 대기 464 + `CountdownEvent_AddCount` 161 → 주장과 일치(720p, 디버그 프로브, 로컬 서버라는 한계 있음). 코드 위치 `progressive.c:1847`, `rfx.c:1091`, `MetalRenderer.swift:1071` 확인.
  - 대조(IronRDP 원문): MIT/Apache-2.0, EGFX 클라이언트 파이프라인 추적 이슈 #1464 는 2026-08-30 종료. `ironrdp-egfx-native` 의 H.264 디코더는 Windows Media Foundation 하나뿐이고 "Other platforms currently have no native decoder". 보고서의 "OpenH264 도 있음"과 버전 0.18.0 은 원문에서 확인 못 함.
- `docs/handoff/research-codecs.md`: H.264 이상은 HEVC 뿐(AV1 은 Microsoft RDP 에 없음, FreeRDP 의 AV1 은 자체 확장). 문서화되지 않은 capability set 11.2~11.5 + codec id 0x0010(HEVC420)/0x0012(HEVC444). 우리 엔진은 이미 광고·디코드함.
  - 대조: `vendor/FreeRDP/include/freerdp/channels/rdpgfx.h` 에 `RDPGFX_CAPVERSION_111…115`, `RDPGFX_CAPS_FLAG_HEVC_ENABLE`, `RDPGFX_CODECID_HEVC420/444` 있음, `libfreerdp/codec/hevc.c` 있음. `Tools/winhost/logs/06-channels.log`: 우리가 10.7 + 11.1~11.5(HEVC 플래그) 광고, 서버 확인은 10.7.
  - 대조(FreeRDP 이슈 #13833 원문): 일반 Windows(Server 2025, 26H1, 26H2 build 26300, Insider)에서 HEVC420 수신 보고. 필요 조건: 하드웨어 HEVC 인코더, `HKLM\System\CurrentControlSet\Control\Terminal Server\AllowReverseConnectGraphicsCaps=1`("없으면 서버가 11.x 를 고르지 않는다"), `HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services\HEVCModePreferred=1`. HEVC444 는 패치된 서버 DLL 에서만. 해상도 한계 언급 없음. 덤프 첨부 있음.
  - 대조(Microsoft AVD 문서 원문): HEVC 는 AVD GPU VM 대상, 클라이언트는 Windows 의 Windows App/Remote Desktop 만("Other platforms and versions aren't supported"), HEVC 에서는 4:4:4 가 4:2:0 으로 떨어짐, "25-50% better data compression", 해상도·fps 한계 미기재.
  - 결론: HEVC 가 4096×2304 한계를 풀어주는지는 문서로 확인 불가 — 호스트에서 레지스트리 2개를 켜고(사용자 승인 필요, 설정 변경) 4112 폭으로 붙어 봐야 안다. 텍스트 선명도는 AVC444v2 보다 나빠질 수 있다(4:2:0).
- **세션 폴더 이동**: 사용자가 세션 작업 폴더를 `/Users/gim-uhyeon/Documents/projectfolder/2025-2026/Naru-remote` 로 바꿈(18:47). 이 시점에 새 폴더는 비어 있었고 프로젝트 전체(11 GB)는 아직 앱이 만든 이전 폴더에 있다. 이동 뒤에 바뀐 `HANDOFF.md`, `research-rust.md`, `research-codecs.md` 만 새 폴더의 같은 경로에 복사해 둠. 스크립트·문서에 박힌 절대 경로(`build/multimon-tests/phase2b/mm-server.sh` 의 `ROOT=` 등)는 옮긴 뒤 고쳐야 한다.

## 1. 지금 상태 한눈에

| 워크스트림 | 상태 | 노트 |
|---|---|---|
| 엔진(연결·NLA·UDP·재연결·통계) | 완료, 로컬 검증 | engine.md, udp-stats.md |
| HEVC/H.264 하드웨어 디코딩 | 완료 | hevc.md |
| 키보드 | 완료 (F15 기대값 2건 테스트 갱신 남음) | keyboard.md |
| 클립보드 | 완료 (붙여넣기 시 메인 스레드 최대 5초 대기 한계) | clipboard.md |
| 라이브러리 UI + 한국어 | 완료 | library.md |
| 적응형 Retina | 구현됨, 링크 기반 전환은 미검증 | (SessionWindowController.swift) |
| **성능/GPU 경로 (60/120fps)** | **진행 중에 멈춘 것으로 보임 — §2** | perf.md |
| 프레임 보간(Apple VT 저지연) | 컴포넌트 완료, **렌더러 미연결** | interpolation.md §4 |
| HDR/색 정확도 | 조사·프로토타입 완료, **구현 전** | hdr.md |
| 멀티 모니터 | 1단계(모델·편집기·좌표·감지) 완료, **2단계(창·렌더러·엔진) 전** | multimon.md §8 |
| 탈출 UI(연결 막대·단축키) | 컴포넌트 완료, **세션 창 미연결** | chrome.md C1–C6 |
| 드라이브 공유·장치 리다이렉션 | 엔진 패치·UI 완료, 세션 쪽 요청 사항 남음 | redirection.md "Requests" |
| USB 리다이렉션 | 완료(드라이버 없는 장치만 가능) | usb.md |
| 벤치 하네스 | 완료 | bench.md |

실제 Windows 호스트로는 **아무것도** 검증되지 않았다. 전부 로컬 FreeRDP 테스트 서버 기준.

## 2. 성능/GPU 에이전트 — 중단 지점 (가장 먼저 확인할 것)

- 07:24 이후 파일 변경·벤치 프로세스가 없다(07:54 확인). 완료 보고는 받지 못했다. 끝났다고 가정하지 말 것.
- perf.md의 STATUS: 마일스톤 1(CPU 경로, patch 0004) 완료. 마일스톤 2(GPU 후처리 경로 + 렌더러 개편)는 구현했고 decbench에서 비트 일치 확인, **종단 수치는 재측정 중**이었다(타일당 dispatch ~420회/프레임 문제를 배칭으로 고친 직후).
- `Sources/NaruSession/MetalRenderer.swift`(07:01), `MetalDesktopView.swift`는 **이미 수정된 상태**. `patches/0004-client-decode-performance.patch`(07:21)가 최신.
- 엔진은 `build/xcframework-perf/`에 스테이징, **`Frameworks/`로 교체 안 됨**.
- 07:56 확인: 현재 트리 전체 `swift build --build-path .build` → Build complete(기존 `Frameworks/` 엔진 기준). 이 세션은 사용량 한도로 여기서 끊겼고, 성능 에이전트는 명시적으로 종료하지 않았다(한도로 함께 끊겼을 수 있음 — 렌더러 파일이 편집 도중 상태일 가능성 확인).
- 재개 시 할 일: ① `swift build`로 현재 트리가 빌드되는지 확인 ② perf.md의 "Renderer"/"Next" 읽고 GPU 경로 종단 벤치 재실행(`scripts/run-bench.sh`, perf.md의 환경변수) ③ 색 회귀 검사(레이어 sRGB 태그 유지, FreeRDP full-range BT.709 식 일치 — hdr.md P0) ④ 내장 120Hz 화면에서 120fps 실측 ⑤ perf.md STATUS를 끝난 것으로 갱신.
- 마일스톤 1 결과(에이전트 보고): 클라이언트 CPU/프레임 AVC444 1080p 42.9 → 5.6 ms, 1440p 107.8 → 9.4 ms. fps는 테스트 서버 인코더(20–40fps)에 묶여 있음. 업스트림 AVC444 다중 사각형 결합이 경쟁 상태로 비결정적이던 것도 수정.

## 3. 엔진 패치와 빌드

`patches/` (pristine 3.34.2에 순서대로 적용, `scripts/build-freerdp.sh`가 내보낸 사본에 적용 — `vendor/FreeRDP`는 수정 금지):

| 패치 | 내용 | 현재 `Frameworks/`에 포함? |
|---|---|---|
| 0001 | VideoToolbox HEVC 디코딩 | 예 |
| 0002 | 테스트 서버 전용(건너뜀) | — |
| 0003 | 연결 정보·통계 접근자 | 예 |
| 0004 | 디코딩 성능(yuv.c/h264.c) (+GPU 경로, 진행 중) | **아니오** |
| 0005 | 드라이브·오디오·프린터 수정 | **아니오** |
| 0006 | urbdrc(USB) + libusb 런타임 로드 | **아니오** |

- 스테이징 빌드: `build/xcframework-perf`(0004), `-redir`(0001–0005, 0004는 06:33 스냅샷), `-usb`(0006). 이전 것: `-prev`, `-next`.
- **해야 할 일: 0001–0006 전체로 한 번 재빌드 후 `Frameworks/` 교체**(기존은 `build/xcframework-prev2/`로 보관):
  `FREERDP_OUT=build/xcframework-all/FreeRDP.xcframework FREERDP_BUILD_DIR=build/freerdp-all scripts/build-freerdp.sh` → 복사 → `.build` 삭제 후 `swift build`.
  `WITH_URBDRC` 기본 ON(처음 한 번 libusb tarball 다운로드 필요; `scripts/build-deps.sh`가 `WITH_LIBUSB=1`로 빌드).
- **위험: 0005 없는 엔진에서 "외장 드라이브 공유" 토글(`/drive:hotplug,*`)은 시동 디스크 전체(`/`)를 공유한다.** 엔진 교체 전에는 앱을 패키징/배포하지 말 것.
- `dist/Naru.app`은 오래됨(보간 설정·멀티 모니터·USB·드라이브 UI 추가 전). 재패키징: `scripts/make-app.sh`(libusb dylib·ko.lproj 복사 포함).

## 4. 남은 통합 작업 (성능 작업이 정리된 뒤, 권장 순서)

세션 쪽 파일(`Sources/NaruEngine/*`, `MetalRenderer.swift`, `MetalDesktopView.swift`, `SessionWindowController.swift`, `RDPSession.swift`)은 성능 에이전트 전용으로 묶어 두었다. §2를 정리한 다음 아래를 **한 번에 한 에이전트씩**(같은 파일을 건드림) 진행:

1. **패치 병합·엔진 교체**(§3).
2. **프레임 보간 연결** — interpolation.md §4: `upload` 끝에서 `ingest`, `draw`에서 `frame(view:at:refreshInterval:)`, `MetalDesktopView.tick`에 `targetTimestamp`, 뷰별 `setView`. HUD 행 추가(원본/출력 fps, 생성/버림, 처리 ms, 배율). 설정은 이미 있음(`PerformanceSettings.frameInterpolation`: off/auto/x2/x3/x4). HDR 스트림에서는 끔.
3. **탈출 UI + 테두리 없는 전체 화면** — chrome.md C1–C6: ⌃⌥⌘ D/M/Esc를 `KeyboardTables.escapeHatchKeys`에 추가, 컨트롤러 액션 연결, 초록 버튼 재지정, 막대 위 포인터 이동이 원격으로 가지 않게 `MetalDesktopView`에 검사(C3), 오버레이에 "전체 화면 나가기". 사용자 결정: **단일 모니터 전체 화면도 테두리 없는 방식**.
4. **멀티 모니터 2단계** — multimon.md §8: C API(`naru_session_set_monitors` / `set_monitor_layout` / `get_display_caps`, **MaxNumMonitors 초과 시 직접 자르기** — FreeRDP disp 버그), `MonitorWindowController`, 뷰별 sub-rect/표면별 텍스처, 입력 매핑, 서버가 단일 데스크톱만 주면 창 하나로 축소(판단은 실제 데스크톱 크기로). 노치 토글(`useNotchArea`, 기본 끔)·창/전체 화면/분할 형태는 모델에 이미 있음.
5. **색/HDR** — hdr.md: P0 색 회귀 검사, P1 디코더가 비트 깊이·색 정보 읽기(10비트/PQ면 10비트 디코딩, CPU 경로는 `VTPixelTransferSession`으로 SDR 변환), P2 뷰별 HDR 표시, 프로필 `hdr: auto/off`. 사용자 방침: **목표는 정확한 색. HDR 없는 프로토콜에서는 정확한 SDR.** SDR→HDR 강조는 넣지 않음.
6. **리다이렉션 세션 요청** — redirection.md: 접속 전 `ConnectionArguments.unavailableSharedFolders(in:)` 알림, 마이크/카메라 권한을 접속 전에 요청(거부돼도 접속), 선택: 세션 중 폴더 추가/제거 C API, 압축 오디오 코덱(Opus/AAC — 지금은 PCM만). usb.md: "macOS가 사용 중" 로그를 세션 배너로(선택).
7. **최종 검증** — 전체 `swift build`, naru-probe로 NLA/UDP/코덱 재확인, `scripts/make-app.sh`, 앱 실행(한국어 UI, 전체 화면 탈출, 보간, 120Hz, 멀티 모니터).

## 5. 사용자 요구사항·결정 (누적)

- 가볍고 빠르고 안정적, RDP 대부분 기능. 오픈소스 적극 참조/도입.
- 적응형 Retina / 60·120fps / GPU·미디어 디코더 활용.
- 프레임 보간: Apple VT 저지연 보간을 넣고 제대로 검증(늦은 프레임 버림, 정지 픽셀 정확 복사, 변화 없으면 보간 안 함, 느리면 처리 해상도 낮춤, 원본이 주사율이면 끔). LSFG/DLSS 파생물 금지.
- 멀티 모니터: 몇 개의 모니터를 어떤 형태로 점유할지 설정에서 관리, 창 모드·전체 화면 모두, 노치 영역 사용은 토글(기본 끔), 디스플레이 목록 자동 갱신 + 수동 새로 고침 버튼.
- 전체 화면에서 빠져나오는 UI가 잘 갖춰져야 함.
- USB 리다이렉션, 드라이브 공유.
- USB 테스트 허가는 **SanDisk 3.2Gen1 (0781:5595, 시리얼 03027015122420155517) 한 대에 한함**(분리·포맷 위험 허용). 다른 장치·허브는 건드리지 말 것.

## 6. 환경 메모

- 프로젝트는 이전 세션이 만든 폴더에 있고 git 저장소가 아니다. 그 세션을 지우면 폴더도 지워진다 — 오래 둘 거면 다른 곳으로 옮기고 `git init` 권장.
- 이전 에이전트들이 남긴 테스트 서버가 127.0.0.1:33890, 33950–33957에 떠 있다(내가 시작한 것 아님 — 종료하지 않음). 33953: NLA(bench/bench), 33955/33957: UDP.
- 디스플레이: 내장 120Hz XDR + MSI MP273U(60Hz). 27USD35는 분리됨.
- 테스트 자료: `build/bench`, `build/clip-tests`, `build/redir-tests`, `build/multimon-tests`(geom, prototype, chrome, editor-shots), `build/interp-tests`, `build/hdr-tests`.
- 미검증 목록(공통): 실제 Windows 전반, 게이트웨이, 실제 한글 입력, 암호 입력 + Keychain 저장, 실제 모니터 분리/연결, 서명된 앱에서의 개인정보 권한 창.
