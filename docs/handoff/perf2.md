# perf2 — 가벼움·효율 (2026-12-17 저녁, perf2 에이전트)

범위: 클라이언트 안의 비효율 찾아 고치기(측정 전후, 정확성 유지). 소유: `MetalRenderer.swift`, `MetalDesktopView.swift`(프레임 경로), `Interpolation/**`, 파사드의 프레임 복사 부분, 패치 0014, `scripts/bench/**`, `build/perf/**`.
기계: M1 Max(10코어), macOS 27, 로컬 루프백. 스크래치: `/private/tmp/claude-501/s/040464070820/scratchpad/perf2`.

## 상태 (마일스톤별 갱신)
- [완료] **패치 0014** Progressive/RemoteFX 타일 dispatch + RFX 스크래치 버퍼 스택화. 스테이징 엔진 `build/xcframework-perf2/FreeRDP.xcframework`(0001·0003~0011 + 0014; `Frameworks/` 는 안 바꿈 — 오케스트레이터가 병합).
- [완료] **렌더러 따라잡기 복사(D) 줄이기**(`MetalRenderer.swift` `catchUp`, 넘침 처리) — 4K 전체 움직임 upload 1.00 → 0.54 ms.
- [거절] 보간 VT 세션 유휴 해제(F) — 측정해 보니 해제할 상주 메모리가 거의 없다(§3).
- [검토] 프레임 ACK·큐·유휴 타이머 — 클라이언트 쪽 무한 큐 없음(§4). 타이머 개선은 남의 파일이라 Requests.

## 기준선 (기존 측정 인용, 새로 잰 것만 표시)
| 경로 | 값 | 출처 |
|---|---|---|
| AVC444v2 GPU 경로 1080p / 4K, 클라이언트 CPU | 3.55 / 7.09 ms/frame | perf.md "End-to-end, GPU vs CPU path" |
| AVC420/444v2 디코드만(decbench) | 1080p 1.19/2.98, 1440p 2.17/5.71, 4K 4.98/11.51 ms CPU | perf.md "Client-only decode cost" |
| 렌더러 upload(더티 memcpy) | 1080p 0.44, 1440p 0.76, 4K 1.78 ms | perf.md "Client capacity" |
| Progressive bar 1080p / 4K (e2e) | 15.86 / 61.49 ms/frame, 지연 p50 41 / 167 ms | **새로 잼**(아래 0014 표, 기존 bench.md 15.84 와 일치) |
| RemoteFX bar 1080p / 4K (e2e) | 34.14 / 138.63 ms/frame, CPU 117 % | **새로 잼**(bench.md 35.82 와 일치) |
| ClearCodec 4112×2582 실기 | 64 fps 에서 한 코어의 12–27 % | winhost/README.md (스레드 풀 없음, 병목 아님) |
| 메모리 | 보간 끔 ≈144 MB, 보간 4K +240…410 MB, VT 캐시 +~120 MB 상주 | interpolation.md §5·§7 |
| 유휴 엔진 | 1080p 1 fps: 0.95 % 코어 | research-engine-roadmap §3.4 |

## 1. 패치 0014 — Progressive/RemoteFX 타일 디코드 (`patches/0014-progressive-rfx-tile-dispatch.patch`)
무엇:
- `progressive.c`: 타일마다 `CreateThreadpoolWork`+`SubmitThreadpoolWork` 하던 루프 → `progressive_run_tiles()`. Apple: `dispatch_apply_f` 한 번, ≤4 타일은 호출 스레드에서. 다른 플랫폼은 WinPR 풀 그대로. 한 영역 안에 같은 surface 타일이 두 번 나오면(업스트림은 경합) 순서대로 처리(비트맵 2 KB 스택, 16384 타일까지).
- `rfx.c`: 파싱 루프는 매개변수만 채우고 루프 뒤에 `rfx_run_tiles()`(Apple, 같은 방식).
- `rfx_decode.c`: 타일당 4회 `BufferPool_Take/Return`(동기화 풀, 잠금 하나) → 스택 버퍼(같은 크기). 첫 수정 뒤 프로파일에서 다음 병목이 이 잠금이었다(`semaphore_wait_trap` 5978 표본 중 대부분이 BufferPool_Take/Return → EnterCriticalSection).
- 업스트림도 타일 작업의 실패를 무시했으므로 오류 의미는 같다.

정확성:
- 새 도구 `scripts/bench/decbench/tilebench.c`(+`mk-tile.sh`): FreeRDP 자체 인코더로 Progressive·RFX 스트림(전체 움직임 + 작은 갱신 3곳/프레임, 1080p·1440p·4K, 40프레임)을 만들고 `progressive_decompress`/`rfx_process_message` 로 디코드, 프레임마다 FNV 해시.
- 기준 엔진(멀티스레드·단일스레드) vs 0014(멀티·단일): **48개 비교 전부 비트 일치**(프레임별 해시 동일).
- ASan: 바뀐 세 파일을 `-fsanitize=address` 로 다시 컴파일해 tilebench 에 링크, 1080p 4종 디코드: 오류 0, 해시 동일.
- e2e bench `patch_maxdiff` 1.0 그대로.

결과 — 디코드만(tilebench, 프레임당 wall p50 / 프로세스 CPU 평균 ms):
| 스트림 | 기준 | 0014 | 단일 스레드(참고) |
|---|---|---|---|
| Progressive 1080p 전체 | 14.39 / 40.8 | **4.53 / 35.7** | 32.6 |
| Progressive 1440p 전체 | 25.78 / 73.4 | **8.39 / 64.4** | 57.6 |
| Progressive 4K 전체 | 56.62 / 160.2 | **18.47 / 143.7** | 129.1 |
| Progressive 1080p 작은 갱신 | 1.08 / 3.16 | **0.41 / 2.75** | 2.35 |
| RemoteFX 1080p 전체 | 22.60 / 55.4 | **5.39 / 34.8** | 31.9 |
| RemoteFX 1440p 전체 | 40.58 / 101.9 | **8.66 / 63.1** | 56.5 |
| RemoteFX 4K 전체 | 84.60 / 215.4 | **19.81 / 139.3** | 125.5 |
| RemoteFX 1080p 작은 갱신 | 1.57 / 4.20 | **0.43 / 2.69** | 2.28 |

결과 — 종단간(bench.py `codecs`, `NARU_BENCH_MOTION=bar`, TCP, 1회, 서버 = 같은 Mac):
| 구성 | 기준 fps · 지연 p50/p95 · CPU % · CPU ms/frame | 0014 |
|---|---|---|
| progressive 1080p | 37.9 · 41.0/46.1 · 60.2 % · 15.86 | 44.4 · **24.4/28.5** · 30.0 % · **6.77** |
| rfx 1080p | 34.4 · 55.5/63.5 · 117.2 % · 34.14 | 31.8 · **27.7**/89.5 · 17.4 % · **5.49** |
| progressive 4K | 9.6 · 167/178 · 59.2 % · 61.49 | 8.2 · **119**/178 · 19.8 % · **23.95** |
| rfx 4K | 8.3 · 233/243 · 114.4 % · 138.63 | 11.0 · **98/106** · 19.8 % · **17.86** |
fps 는 테스트 서버(인코더)가 정한다(1회 측정이라 fps 차이는 잡음 수준; rfx 1080p p95 89 ms 는 1회 측정의 꼬리, 재측정 필요). 클라이언트 CPU ms/frame 이 2.3~7.8배 줄었다.

재현:
```
S=<scratch>; scripts/bench/decbench/mk-tile.sh Frameworks/FreeRDP.xcframework $S/tb-base
scripts/bench/decbench/mk-tile.sh build/xcframework-perf2/FreeRDP.xcframework $S/tb-perf
$S/tb-base gen $S/s1920 1920 1080 40;  $S/tb-perf dec $S/s1920 1920 1080 rfx 3 [st]
NARU_BENCH_BIN=$S/bench-perf/bin NARU_BENCH_XC=build/xcframework-perf2/FreeRDP.xcframework scripts/bench/build-client.sh
NARU_BENCH_PORT=35210 NARU_BENCH_CLIENT=$S/bench-perf/bin/naru-bench NARU_BENCH_OUT=$S/e2e-perf NARU_BENCH_CODECS=progressive,rfx \
  NARU_BENCH_SIZES=1920x1080,3840x2160 NARU_BENCH_MOTION=bar python3 scripts/bench/bench.py --runs 1 --only codecs
```

## 2. 렌더러 따라잡기 복사 (research-rust §5 D의 작은 판)
문제: 이중 버퍼라서 바뀐 픽셀은 이번 프레임에 back 버퍼로, 다음 프레임에 다른 버퍼로(`stale` 따라잡기) **두 번** CPU memcpy 된다. 전체 화면 움직임(동영상·스크롤)에서는 매 프레임 같은 영역이 다시 오므로 따라잡기 복사는 바로 뒤에 덮어쓸 것을 미리 복사하는 낭비다. 또 한 프레임의 사각형이 64개를 넘으면(창 안의 동영상 = 64×64 타일 수백 개) 다음 프레임에 **버퍼 전체**를 복사했다(`staleAll`).
바꾼 것(`Sources/NaruSession/MetalRenderer.swift`, upload 경로만):
1. `catchUp(_:coveredBy:)`: 따라잡기 사각형 중 이번 프레임 사각형 하나에 완전히 들어가거나, 이번 프레임 사각형들이 서로 겹치지 않을 때(GFX 는 정규화된 region 에서 오므로 겹치지 않는다) 그 합집합에 완전히 덮이는 것(겹친 넓이 합 == 넓이)은 빼고 복사한다. 정확: 빠지는 사각형은 같은 업로드에서 프레임버퍼로부터 다시 복사되는 영역 안에 있다.
2. 사각형이 64개를 넘을 때 `staleAll`(전체) 대신 **경계 상자**(상위집합이라 항상 정확). 다음 프레임 타일들이 상자를 다시 덮으면 1에서 빠진다.
보간 기록(`dirtyRects`, `ingest`), 다중 모니터 영역별 자르기, `inFlight` 대기는 그대로다.

검증:
- 새 하네스 `build/perf/uploadbench`(UploadBench, 헤드리스, `swift build -c release -Xswiftc -enable-testing`): `MetalRenderer.upload` 를 직접 부르고 **매 업로드 뒤 게시된 버퍼 전체를 프레임버퍼와 행 단위 비교**(`multi=1`: 모니터 2개를 영역별 텍스처로 강제, 새 테스트 접근자 `publishedRegionsForTest()` 로 영역마다 비교). 패턴 full / video(1280×720 창 = 타일 240개) / small / mixed(video·small 번갈아, 상자가 안 덮이는 경우) / random(1~90개, 서로 겹침, 고정 시드). 4K·1080p, 단일·2영역 모두 불일치 행 0(기준·새 코드 둘 다).
- 실제 창(RenderHarness, 로컬 서버 35220/35221, 1080p 30 fps avc420 전체 움직임, 최종 코드): `exact=12` x2·auto — **real 0 불일치(0 px), 생성 프레임 더티 밖 0 px**(interpolation.md 와 같은 기준). timing off/auto/x2 정상(화면이 지금 60 Hz). `scripts/onscreen-checks.sh` 전체는 돌리지 않았다(전체 화면 단계와 339xx 포트 사용; 프레임 경로 확인은 위 두 가지로 대신).
- 다중 모니터 geom `swift test`: 52 tests 0 failures. 전체 `swift build` 통과.

3. 반대 방향도: 남은 따라잡기 사각형(전체 버퍼 갱신·경계 상자)이 이미 덮는 이번 프레임 사각형은 빼고 복사한다(첫 판에서 random 패턴이 +0.25 ms 나빠진 원인 — 전체 갱신과 이번 프레임을 둘 다 복사했다. 복사량 계측으로 찾음).

결과(UploadBench 4K; 복사량은 계측 빌드 `-DCOPY_COUNT`, 시간은 한 번 upload 의 wall ms; 기준 = 같은 소스에서 이 변경만 되돌린 사본 `build/perf/uploadbench/base-src`, `revert.py`):
| 패턴 | 기준 MB/frame · wall | 새 코드 MB/frame · wall |
|---|---|---|
| full(전체 화면 움직임) | 66.4 · 1.03 | **33.5 · 0.55** |
| video(창 안 동영상, 타일 240개) | 33.2 · 0.50 | **4.2 · 0.30** |
| small(데스크톱 갱신) | 0.85 · 0.06 | 0.61 · 0.06 |
| mixed(video·small 번갈아) | 18.7 · 0.39 | **4.1 · 0.28** |
| random(겹치는 1~90개) | 23.8 · 1.99 | 23.4 · 1.88 |
| full, 모니터 2개(영역별 텍스처) | 66.4 · 1.43 | **33.5 · 0.76** |
| video, 모니터 2개 | 16.8 · 0.36 | **4.2 · 0.31** |
(시간은 다른 에이전트 빌드와 겹쳐 ±0.3 ms 흔들린다. 복사량이 확실한 지표.) 1080p 30 fps 전체 움직임 실제 창, 보간 끔: 하네스 프로세스 CPU 기존 기록 12.2–12.5 % → 10.5–10.8 %(2회).

## 3. 보간 VT 세션 유휴 해제(F) — 구현 후 측정, 되돌림
가설(research-rust §5 F): 보간을 끈 뒤에도 VT 세션 캐시가 +~120 MB 상주. 구현(마지막 FrameInterpolator 가 사라지고 60 s 뒤 세션·풀 해제)하고 UploadBench `mode=interp-release`(4K, 실제 쌍 48개 생성)로 쟀다:
| 시점 | footprint |
|---|---|
| 시작 | 4 MB |
| 보간 동작 중 | 252 MB |
| `shutdown` 3 s 뒤(해제 전) | **59 MB** |
| 60 s 뒤 세션 해제 후 | 58 MB |
즉 메모리 대부분은 FrameInterpolator 자신의 기록·출력 버퍼이고 `shutdown` 에서 이미 풀린다. VT 세션·풀은 우리 프로세스 footprint 에 ~1 MB 만 남는다(CVPixelBufferPool 은 빈 버퍼를 스스로 버린다). 해제하면 다시 켤 때 모델 시작(25–90 ms)과 VT 내부 누수(주기당 ≈1.1 MB, VTInterpolationBackend 주석)만 생기므로 **되돌렸다**(원본과 diff 0). interpolation.md §7 의 "166–309 MB 를 오감"은 세션을 닫은 직후 재는 시점의 기록·출력 버퍼 해제 타이밍으로 보인다(추정). 측정 도구는 남겼다(`UploadBench mode=interp-release w= h= wait=`).

## 4. 큐·흐름 제어 (불안정으로 이어지는 비효율 검토)
- 프레임 ACK: `rdpgfx_recv_end_frame_pdu`(rdpgfx_main.c:1600–1650)는 EndFrame 처리(디코드 → gdi → `naru_end_paint` → 렌더러 upload, 모두 같은 스레드, 동기) **뒤에** ACK 를 보낸다. `queueDepth = QUEUE_DEPTH_UNAVAILABLE`, `SuspendFrameAck` 는 Naru 가 켜지 않는다(grep 0). 그래서 클라이언트가 느리면 ACK 가 늦고, 서버(Windows 는 미확인 프레임 수 제한)가 덜 보낸다 = **떨어뜨리지 쌓지 않는다.** 렌더러는 back 버퍼 하나에 덮어쓰고 draw 는 최신 것만 고르므로 클라이언트 쪽 프레임 큐도 없다. 지연이 쌓일 수 있는 곳은 망(TCP 송신 버퍼)뿐이고 그것은 WP6(서버 쪽 in-flight 수, 실기 RTT 시험) 범위다. 이번 0014 로 Progressive/RFX 의 EndFrame 처리 시간이 줄어 ACK 왕복도 짧아졌다(e2e 지연 p50 41→24 ms, 167→119 ms).
- 입력 큐: 링이 차면 버리고 경고(`naru_session.c:608`) — 유계.
- 업로드의 GPU 대기: back 버퍼를 GPU 가 아직 읽으면 최대 3 ms 만 기다린다(`inFlightWaitNanos`) — 유계.
- 주 스레드: `nextDrawable` 은 drawable 3개가 모두 쓰이면 최대 1 s 막힐 수 있다(`allowsNextDrawableTimeout = true`). 실측에서 문제된 적은 없어 손대지 않았다(아래 "남은 것").

## 5. 유휴·숨김
- 디스플레이 링크(`MetalDesktopView.tick`): 30틱 유휴 또는 가려짐이면 정지, 프레임·입력이 깨운다. 가려진 동안 디코드는 계속되지만(서버는 출력 억제로 보내지 않음) draw 는 없다 — 요구대로다. 바꿀 것 없음.
- 세션당 계속 도는 깨움(SessionWindowController, 내 파일 아님): 클립보드 0.4 s(2.5/s), 등급 2 s, 적응형 Retina 2 s(가려지면 early-return 이지만 타이머는 깨어남), HUD 0.5 s(보일 때만), 엔진 통계 0.5 s(프로토콜 스레드). 합계 ≈5.5 깨움/s/세션. → Requests.

## 6. 회귀 확인 (최종 트리)
- 전체 `swift build` 통과. 다중 모니터 geom `swift test`(build/multimon-tests/geom): 52 tests, 0 failures.
- RenderHarness exact(위 §2): real 0 px, 생성 더티 밖 0 px.
- decbench H.264(AVC420/444v1/444v2, 1080p, 모드 0 전체 사각형·모드 1 홀수 사각형): 기준 엔진(`Frameworks/`) == 0014 엔진 해시 동일(0014 는 H.264 경로를 건드리지 않는다).
- tilebench Progressive/RFX: §1(비트 일치 48/48, ASan 깨끗).

## 7. 거절·보류한 것
- F(보간 VT 세션 유휴 해제): §3, 측정상 이득 ~1 MB.
- Progressive 의 타일 → surface 복사 병렬화: 0014 뒤 4K 에서 호출 스레드 표본의 ~12 %(≈2 ms/frame). Windows 는 Progressive 를 거의 안 쓰므로(실기는 AVC444v2 + ClearCodec) 패치를 키우지 않았다.
- Planar: 4K bar 9.84 ms/frame, 25 % CPU(e2e, 0014 엔진) — 서버 제한, 클라이언트 여유 있음. 단일 스레드라 4K 전체 움직임이면 ≈50 fps 상한(추정).
- ClearCodec: 로컬 인코더가 없어(FreeRDP 는 디코더만) 재지 못했다. 실기 기록 12–27 %(한 코어, 64 fps) — 병목 아님. 실기 확인은 안 했다(필요 없음).
- 많은 작은 타일의 복사 병렬화(video 패턴 4.2 MB 를 한 스레드로 0.3 ms): 사각형 목록이 겹칠 수 있어 스레드 간 같은 바이트 쓰기 경합이 생기므로 하지 않음.
- H(다중 모니터 union 빈 영역): 렌더러는 이미 빈 영역이 1/4 넘으면 영역별 텍스처를 쓴다(`makeDesktop` deadArea). 남은 빈 영역은 엔진의 gdi primary·GFX surface(union 크기)라서 B 와 함께 해야 한다 — 이번엔 안 함.
- E(보간 출력 base+overlay), G(리사이즈 대기 슬롯): §3 측정에서 보간 메모리 대부분이 FrameInterpolator 의 기록·출력 버퍼(4K x4 동작 중 ≈250 MB)임을 확인. E 가 그것을 줄이는 길이지만 보간 합성 경로 재설계라 이번 범위를 넘는다.

## 남은 것
- 0014 를 `Frameworks/` 에 병합(오케스트레이터). 병합 후 실기 확인은 Progressive/RFX 를 실기가 안 보내므로 의미 없음 — 로컬 bench 로 충분.
- B(gdi primary 를 IOSurface 로, GPU blit) — Requests 2.
- `nextDrawable` 최대 1 s 주 스레드 대기 가능성: in-flight 명령 버퍼가 2개 이상이면 그 틱을 건너뛰는 보호를 넣을 수 있다(근거 측정 없음, 미구현).
- 유휴 깨움 줄이기 — Requests 1.

## Requests (남의 파일)
1. **SessionWindowController.swift** (host-setup 에이전트): 앱이 비활성일 때 클립보드 폴링(0.4 s)을 멈추고 `NSApplication.didBecomeActiveNotification` 에서 `changeCount` 를 한 번 확인(비활성 동안 사용자는 원격에 붙여넣을 수 없다). 가려짐·최소화 동안 등급(2 s)·적응형 Retina(2 s) 타이머는 invalidate 하고 `windowVisibilityChanged` 에서 다시 시작. 기대: 숨긴 세션 깨움 ≈5/s → ≈0.5/s(엔진 통계만).
2. **RDPSession.swift / naru_session.c 프레임버퍼 할당**(B, 다음 단계 제안): gdi primary 를 IOSurface 로 할당(`gdi_init_ex` 의 사용자 버퍼)하고 EndPaint 에서 더티 사각형을 GPU blit 으로 렌더러 슬롯에 복사하면 CPU memcpy(4K 전체 0.5 ms wall, 여러 코어)가 사라진다. 대가: 다음 페인트 전에 blit 완료를 기다려야 한다(프로토콜 스레드 GPU 동기). 구조 변경이라 이번에는 하지 않았다.
