# present-latency — upload→photon, 표시 경로, 입력 지연 (2026-12-17 밤, present 에이전트)

소유: `Sources/NaruSession/MetalRenderer.swift`, `MetalDesktopView.swift`, `Interpolation/**`(이번에 안 바꿈), `Support.swift` 의 FrameSignal(작은 추가).
기계: M1 Max, macOS 27, **지금 연결된 화면은 60 Hz 4K 외장 2대뿐**(120 Hz 행은 못 쟀다). 창 모드만 쟀다. 전체 화면(direct-to-display)은 "작고 어둡게" 규칙과 충돌해서 재지 않았다.
스크래치: `/private/tmp/claude-501/s/040464070820/scratchpad/present`(proto/, inlat/, *.jsonl, show.py, run-*.sh).

## 0. 요약
- **"upload 뒤 ~30 ms"의 정체**: 창 모드의 Metal 레이어는 WindowServer 가 합성한다. drawable 커밋이 래치 마감(vsync 전 약 0.7–1.2 ms) 안에 들어오면 그 vsync 다음 refresh 에, 놓치면 한 refresh 더 늦게 화면에 나온다. 즉 **커밋→glass = (다음 래치까지 남은 시간) + 1 refresh**.
- 지금 기본 경로는 display link tick(대개 vsync 직후)에서 그린다. 래치 직후 커밋이라 **최악의 위상**이고, 커밋→glass 가 거의 항상 2 refresh(60 Hz 33 ms)다. 여기에 도착→tick 대기 0–1 refresh 가 더해진다.
- **drawable 큐 고착**: drawable 은 순서대로 최소 1 refresh 씩 표시된다. 한 래치 창에 커밋이 2개 들어가거나 래치를 한 번 놓치면 큐가 생기고, 프레임이 매 refresh 오는 동안은 빠지지 않는다(+1~2 refresh, 실측 커밋→glass 49.9 / 65 ms, 도착→glass 56.8 / 61.7 / 85.7 ms). 예전 표의 들쭉날쭉한 값(25 / 31.8 / 38 / 48.6)은 이것과 로컬 서버 위상 고정 때문이다.
- 측정 방법: "표시"는 `MTLDrawable.presentedTime`(화면 캡처가 아님)이다. 캡처 지연이라는 측정 인공물은 없다. 남는 인공물은 두 가지다. ① presentedTime 은 scanout 시작 시각이라 화면 아래쪽 픽셀은 최대 1 refresh 뒤, 거기에 패널 응답 시간이 더해진다(모든 방식에 공통). ② 로컬 테스트 서버는 Mac 과 같은 시계로 돌아서 도착 위상이 고정된다. 그래서 60 fps 의 평균은 대표값이 아니다(같은 설정이 21~57 ms). 위상이 흐르는 원본(59/59.5/45 fps, 지터)으로 재야 한다.
- 결과: **late-latch(JIT) 스위치**가 고착을 없애고 p95 를 10–15 ms 줄인다(기본 꺼짐). 창 모드·sync on 의 물리적 하한은 도착→glass ≈ T/2 + T(60 Hz 평균 25 ms, 120 Hz 12.5 ms)다. 그 아래는 sync off 뿐인데 tearing 과 간격 불규칙 위험이 있어 실험 스위치로만 넣었다.

## 1. 스위치 (전부 기본 꺼짐 — 꺼 두면 동작이 예전과 같다)
| 스위치 | 켜는 법 | 하는 일 |
|---|---|---|
| late-latch (권장 후보) | `NARU_PRESENT_JIT=1`, `NARU_LOW_LATENCY_PRESENT=1`, UserDefaults `NaruLowLatencyPresent`(bool) | 래치 창당 커밋 1회. 빈 창이면 도착 즉시 그리고, 찬 창이면 다음 래치 − lead 에 그 순간의 최신 프레임을 그린다(main 큐 타이머, leeway 0.1 ms). lead 는 3 ms 에서 시작해 래치를 놓치면 +1 ms(최대 10), 120번 연속 정시면 −0.25 ms(최소 2). 큐 배출: 표시된 프레임 2개가 연달아 최선 시각보다 반 refresh 이상 늦으면 래치 창 하나를 비운다. 보간이 켜져 있으면 쓰지 않는다(tick 경로 그대로). |
| on-arrival | `NARU_PRESENT_ON_ARRIVAL=1` | 위에서 late-latch 를 뺀 것(빈 창이면 즉시, 아니면 tick). 위상 고정 상태에 갇힐 수 있다(§3). JIT 로 대체됨. |
| paced | `NARU_PRESENT_PACED=1` | tick 만 쓰고 창당 1커밋 + 큐 배출만 한다. |
| no-vsync (실험) | `NARU_PRESENT_NOVSYNC=1`, UserDefaults `NaruPresentNoVSync` | 창 모드에서 `displaySyncEnabled=false`, drawable 2개, 도착 즉시 그림. 전체 화면이면 sync on. **tearing 미검증, 권장하지 않음**(§4). |
| 포인터 이동 즉시 전송 | `NARU_INPUT_IMMEDIATE_MOVE=1` | 이동을 display tick(최대 1 refresh)까지 모으지 않고 바로 엔진 링에 넣는다. 링이 연속 이동을 합친다(`naru_cmd_push`). 오케스트레이터가 실기에서 확인: 버튼 쌍 정상. |
| 진단 | `NARU_PRESENT_DEBUG=1` | pacer 가 표시마다 한 줄씩 출력. |

## 2. 무엇을 바꿨나 (코드)
- `MetalRenderer.swift`
  - `PresentTrace` 에 단계 시각 추가(drawStart, gotDrawable, committed, scheduled, gpuStart/End, linkTimestamp, onArrival). `presentTrace` 가 nil 이면(앱) 계산하지 않는다.
  - `draw(...)` 에 기본값 인자 `linkTimestamp`, `onArrival`, `presented:`(커밋 시각과 presentedTime 피드백)를 추가했다. `DrawResult.committed`, `interpolationActive` 도 추가.
  - **P0 in-flight 덮어쓰기 수정**(§6): GPU 가 아직 읽는 back 버퍼에는 절대 쓰지 않는다. 3 ms 를 기다려도 안 풀리면 이번 프레임의 사각형을 `Desktop.deferred` 에 쌓고 게시하지 않는다. 다음 upload 가 그 사각형을 프레임버퍼에서 함께 복사한다. 진단 `uploadWaitStats()` (waits, waitMs, deferred, inFlightWrites).
- `MetalDesktopView.swift`: 스위치들, `PresentPacer`(래치 창 계산, 큐 배출, late-latch 시각과 적응형 lead), `drawOnArrival`/`commitNow`/`scheduleJIT`/`jitFire`, no-vsync 전환(`updateVSyncMode`), 포인터 즉시 전송. 오케스트레이터가 넣은 `NARU_INPUT_TRACE` 블록은 그대로 뒀다.
- `Support.swift`: `FrameSignal.addTap(wake:arrival:)`. arrival 클로저가 있을 때만(스위치 켬) 프레임마다 main 큐 디스패치 1회(합쳐서 처리)를 한다.
- 하네스 `build/perf/harness/Sources/RenderHarness/main.swift`: 결과에 `stages`(단계별 p50/p95/p99), `latency_p99/mean`, `source_frames_not_shown`, `upload_gpu_waits/…/deferred/inflight_writes` 추가. `gpustall=N` 스트레스(그릴 때마다 256 MB GPU 복사 N회).
- 독립 프로토타입 `scratchpad/present/proto/main.swift`: 위상 스윕(`strat=phase phi=`), tick/arrival/MDL/sync off 비교.

## 3. 측정 — 원인
위상 스윕(프로토타입, 커밋을 vsync 뒤 φ ms 에 따로따로 1개씩, 큐 없음, 60 Hz):
| φ (vsync 뒤 ms) | 0.3 | 2 | 4 | 8 | 12 | 15 | 15.5 | 16.0 | 16.4 |
|---|---|---|---|---|---|---|---|---|---|
| 커밋→glass ms | 32.6 | 31.0 | 28.9 | 25.0 | 20.3 | 18.1 | 17.3 | 32.9 | 32.5 |
→ 래치 마감은 vsync 전 0.7–1.2 ms 다(다른 화면 부하가 있을 때 한 번 다르게 보인 적이 있어 lead 를 적응형으로 만들었다). `CAMetalDisplayLink`(preferredFrameLatency 1/2)는 59–60 ms 로 더 나빴고, `maximumDrawableCount` 2/3 은 차이가 없었다.

## 4. 측정 — 전/후 (도착→glass, RenderHarness, 실제 세션 창 480x300 pt alpha 0.2, 60 Hz, AVC444 1080p bar, 보간 off)
p50/p95 ms. 같은 설정도 실행마다 tick 위상이 달라 base 가 크게 흔들린다(그래서 2회씩).
| 원본 | base (기본 경로) | JIT |
|---|---|---|
| 59 fps (위상 흐름) | 30.1/44.0, 36.7/48.0, 38.1/47.5 | 26.6/33.9, 27.1/37.7, 26.7/33.3 |
| 45 fps | 24.4/36.0, 32.5/49.4 | 24.4/31.1, 26.9/32.8 |
| 30 fps | 26.6/42.6, 29.6/30.6, 24.1/40.8 | 26.8/27.6, 29.1/30.4, 23.9/25.3 |
| 60 fps (위상 고정) | 56.8/57.7(큐 고착), 38.7/39.7, 21.0/37.8 | 33.0/33.7, 39.1/55.9(이 회차 원본 53.8 fps), 29.6/33.3 |
| ~100 fps(120 설정) | 39.6/57.1 | 30.5/46.7 |
| 나쁜 회선 RTT 150 ms (≈48 fps) | 24.2/43.5, 26.4/42.8, 28.7/46.5 | 26.9/33.8, 27.8/36.7, 27.0/43.1 |
| 나쁜 회선 RTT 60 + 손실 2 % + 8 Mbit/s | 17.5/49.1, 41.4/42.3 | 32.1/32.9, 22.7/23.7 |
표시 간격(1 refresh 간격 비율, p95/p99)은 모든 행에서 base 와 같거나 낫다. 예외는 RTT150 1회(src 가 37 fps 로 떨어진 회차, 원인 미확인 — 다시 잴 것). CPU 는 ±0.5 %p, GPU 는 커밋→GPU 끝 0.25–1.4 ms 다. 보지 못하고 지나간 프레임 수는 같다. 픽셀: JIT 는 어느 프레임을 언제 그릴지만 바꾸고 그리기 경로(셰이더·샘플러·텍스처)는 그대로다. 보간 x2 exact 12+12: real 0 px, 생성 프레임 더티 밖 0 px(base·JIT 모두). 보간 off 경로는 하네스의 exact 대상이 아니라서(seq 0) 따로 읽어 보지는 않았다.

프로토타입(위상이 흐르는 59.5 fps, 지터 6–12 ms, 2회): tick 40–42/47–56 → arrival+pacer 27–32/34–42. tick 은 지터가 있으면 2 refresh 간격이 많고(180/268 만 1 refresh) arrival 은 358/360 이다.

sync off(프로토타입, d = drawableCount): 59.5 fps d2 8.8/17.3/20.2(p50/p95/p99), 60+지터 d2 8.3/17.6, 30 fps d3 7.7/31.7, **120 fps d2 66.9(큐 고착)**, 60+지터 d3 12.0/43.5. **앱 안에서는 오히려 나빴다**: 60 fps 46.8/60.4(1 refresh 간격 63.8 %), 59 fps 33.1/45.0, 30 fps 12.3/40.7. 또 presentedTime 이 vsync 격자에서 벗어난다(간격 히스토그램에 0 refresh 칸). WindowServer 가 vsync 를 안 맞추는 것(=tearing)인지 타임스탬프만 부정확한 것인지는 캡처로는 판정할 수 없다. → 권장하지 않음. 실기에서 눈으로 확인하기 전에는 쓰지 말 것.

## 5. 남는 하한과 다음 수단
- 창 모드·sync on: 도착→glass ≥ (다음 래치까지) + 1 refresh. 60 Hz 평균 25 ms, 120 Hz 12.5 ms. 목표 "1 refresh + 4 ms" p50 은 창 모드 sync on 으로는 불가능하다(도착 위상이 래치 직전일 때만 된다).
- 더 줄이려면: ① 전체 화면 direct-to-display(WindowServer 합성 생략, 1 refresh 절약 기대 — 미측정, 사용자 화면을 덮어야 해서 이번에는 안 했다. JIT 가 sync on 그대로라 거기서도 맞다). ② 120 Hz 화면(하한이 절반). ③ 서버 프레임 도착 위상 맞추기(불가: 원격 제어 밖).
- 입력 쪽: 포인터 이동 즉시 전송(스위치)으로 최대 1 refresh 를 아낀다. 원격 포인터는 로컬 NSCursor 로 그려져 포인터 자체는 지연이 없다. 느껴지는 지연은 원격이 그리는 것(창 끌기·타이핑 반향·hover)이다.

## 6. P0 — GPU 가 읽는 버퍼 덮어쓰기 (리뷰 1번): **버그 맞음, 고쳤다**
- 원래 코드는 back 버퍼의 `inFlight > 0` 이면 최대 3 ms 기다리다가 시간이 지나면 **그냥 복사했다**(GPU 가 읽는 IOSurface 를 CPU 가 덮어씀 → 찢어진·섞인 프레임).
- 지금: 3 ms 뒤에도 잡혀 있으면 쓰지 않는다. 이번 사각형은 `deferred` 에 쌓이고(64개를 넘으면 경계 상자) 프레임 하나를 건너뛴다. 다음 upload 가 함께 복사한다. 지연을 추가하지 않고 세 번째 슬롯도 쓰지 않는다. 소유 확인 카운터 `inFlightWrites` 는 복사 직전에 잠금 아래에서 센다. draw 는 front 만 샘플하므로 그 시점 이후 back 은 게시 전까지 우리 것이다.
- 스트레스(RenderHarness `gpustall`, 1080p 60 fps): stall 0 → waits 0. stall 4(GPU 10 ms/그리기) → waits 1, deferred 0. stall 12(GPU 18–35 ms) → waits 3, **deferred 2(= 예전 코드라면 덮어썼을 횟수), inflight_writes 0**. 정상 부하(1080p60, 4K 전체 움직임, 보간 auto)에서는 waits 0 이었다. 즉 평소에는 생기지 않고 GPU 정체 때만 생긴다.
- 남은 구멍: 미뤄진 프레임 뒤에 서버가 아무것도 안 보내면(정지 화면) 그 사각형은 다음 갱신 때까지 화면에 안 나온다. 고치려면 프로토콜 스레드를 깨워 다시 게시해야 한다 → Requests 1.

## 7. Part 3 — 입력 지연 (naru_send → 소켓 write)
도구: `scratchpad/present/inlat/` — `inlat`(naru-bench.c 에 50–100 ms 마다 스캔코드 16개 burst 를 보내고 t0 를 기록하는 스레드를 더한 것, 원본 파일은 안 바꿈) + `wlog.dylib`(DYLD 로 write/send 를 끼워 소켓 write 시각과 크기를 기록) + `an.py`(입력 write 는 27 바이트, t0 뒤 첫 입력 write).
| 조건 | send→wire p50/p95/p99/max ms |
|---|---|
| 유휴 1080p 1 fps | 0.48/2.80/4.35/4.45 |
| 1080p 60 fps AVC444 | 0.15/0.21/0.45/13.19 |
| 4K 60 fps Progressive(서버 한계 ≈10 fps, 프레임 지연 98 ms) | 0.17/0.21/0.23/0.51 |
| 1080p60 + 2.5 s 마다 1.5 s TCP 정지 뒤 몰아받기(relay2) | 0.17/0.53/1.04/1.85 |
| 4K AVC444 | 못 잼(벤치 클라이언트의 첫 유효 프레임 판정이 4K 에서 열리지 않음) |
결론: 프로토콜 스레드의 디코드가 입력을 수 ms 넘게 막는 경우는 측정되지 않았다(최대 13 ms 1회). 입력 경로를 재설계할 근거가 없다. 다만 HEVC·4K AVC444 는 못 잰 채로 남았다.
입력 링(2048) 포화: 위 정지 시나리오에서는 채워지지 않았다. relay 정지는 소켓 write 를 막지 않기 때문이다. 링은 실제 반쯤 죽은 TCP 에서 송신 버퍼가 가득 차 write 가 막힐 때만 찬다. 연속 이동은 합쳐지므로 키·버튼 2048 개가 쌓여야 하고, 생존 감시(≈8 s)가 먼저 끊는다. 그래도 가득 찰 때 key-up/button-up 을 버리는 것은 고칠 일이다 → Requests 2.

## 8. Part 2 — 프레임버퍼 복사 (이번에 못 함)
우선순위 변경(지연이 Rev.1 차단 요인)으로 측정·설계를 하지 못했다. 출발점: research-rust.md(경로별 데스크톱 크기 버퍼 3–6개), perf2.md §2(렌더러 따라잡기 복사 4K 33.5 MB/frame). 제안 B(gdi primary 를 IOSurface 로, GPU blit)와 VT 출력 CVPixelBuffer → CVMetalTextureCache 직결이 다음 단계다.

## 9. 리뷰 2·3번 — 시간 부족으로 미착수
- (2) 해상도 변경 뒤 "≥90 % 칠해짐" 판정(`upload` 의 `covered[i] += 넓이`)은 겹친 사각형을 중복으로 센다. 코드상 지적이 맞다. 같은 띠가 9번 오면 90 % 로 판정된다. 합집합 넓이로 바꿔야 한다(미구현).
- (3) `catchUp` O(n²): 미측정·미구현.

## Requests (남의 파일)
1. **naru_session.c / RDPSession.swift**(liveness 담당): 렌더러가 upload 를 미뤘을 때(§6) 프로토콜 스레드를 깨워 미뤄진 사각형을 다시 게시하는 경로. 제안: `MetalRenderer` 에 `onDeferredUpload: (() -> Void)?`(GPU 완료 핸들러에서 호출)를 두고, 세션이 `naru_cmd_wake` 류로 프로토콜 스레드에서 `upload(rects: deferred)` 를 부르게 한다(프레임버퍼는 프로토콜 스레드만 안전하게 읽는다). 필요하면 렌더러 API 는 내가 만든다.
2. **naru_session.c `naru_cmd_push`**: 링이 가득 차면 새 이벤트를 버린다(key-up/button-up 포함). 제안: 가득 찰 때는 가장 오래된 MOUSE_MOVE 를 먼저 버리고, up 이벤트는 항상 받는다(예약 슬롯 몇 개), 또는 가득 차면 이후 down 만 버리고 up 은 보관.
3. 설정 화면(소유자): `NaruLowLatencyPresent` 를 실기 확인 뒤 기본 켬 후보로. no-vsync 는 숨긴 실험값으로만.

## 남은 것
- 실기(오케스트레이터)에서 JIT 확인: 연속 스크롤·창 끌기의 커밋→glass 히스토그램이 2 refresh 에 몰리지 않는지(`NARU_PRESENT_DEBUG=1`).
- 120 Hz 화면 행 3개(120→120, 60→120, 30→120), 전체 화면 측정.
- HEVC·4K AVC444 입력 지연, Part 2 전부, 리뷰 2·3번.
- `NARU_PRESENT_PACED`/`ON_ARRIVAL` 은 JIT 가 확정되면 지운다.
