# 프레임 ACK 흐름 제어 (엔진 WP6) — frame-ack 에이전트, 2026-12-17 21:00–22:30

표기: **[문서]** 공개 사양 · **[코드]** 파일:줄 · **[측정]** 이번에 잰 값 · **[추정]** 근거 있는 판단.
상태: **마감**(Rev.1 범위 축소 지시). 기본값은 **꺼짐**(`NARU_FRAMEACK_DEFAULT_POLICY = NARU_FRAMEACK_OFF`, 오케스트레이터가 정함). 꺼짐이면 동작은 이전과 같다(아래 §2 "꺼짐일 때").

## 0. 요약
- **엔진 패치 0018 은 만들지 않았다.** FreeRDP 의 공개 콜백(`RdpgfxClientContext.OnOpen` 의 `do_frame_acks`, `FrameAcknowledge`)만으로 파사드가 ACK 를 완전히 넘겨받을 수 있었다. 새 파일 `Sources/NaruEngine/naru_frameack.c` + 작은 훅들. `vendor/`, `patches/`, `Frameworks/` 는 손대지 않았다.
- **시험대(FreeRDP shadow, 미확인 프레임 한도 8)** [측정, 작은 갱신 1080p60, TCP]:

| RTT | 기본(off) fps · 간격 p95 · 지연 p50/p95 | suspend | auto |
|---|---|---|---|
| 0 | 59.9 · 18 · 12/14 | 59.7 · 18 · 12/13 | 60.0 · 18 · 12/14 |
| 50 | 60.0 · 18 · 38/39 | 60.0 · 18 · 38/41 | 60.0 · 18 · 37/39 |
| **150** | **48.5** · 41 · 93/101 | **60.0** · 18 · 88/89 | **59.4** · 18 · 88/90 |
| 300 | 25.2 · 211 · 165/175 | 60.0 · 18 · 162/164 | 60.0 · 18 · 162/164 |
| 600 | 12.9 · 384 · 318/333, 정지 14회 | 60.0 · 18 · 312/313, 0회 | 60.0 · 18 · 312/313, 0회 |

  RTT 150 ms: **47.7(이전 측정)/48.5 → 60.0 fps**, 프레임 간격 p95 41 → 18 ms, 지연 p50 −5 ms. RTT 300·600 ms 에서는 2.4–4.7배.
- **위험은 실재한다** [측정]: 대역이 인코더보다 좁을 때(2 Mbit/s, 전체 움직임) ACK 를 끄면 지연이 **11–16 s 까지 계속 늘고** 250 ms 넘는 정지가 56–97회. 느린 클라이언트(프레임당 25 ms 처리 주입)에서도 suspend 는 지연 7.5 s·RSS +26 MB 로 쌓였다. 기본 ACK 는 두 경우 모두 유계(0.5–0.7 s, 정지 0회).
- **auto(적응형)** 는 위 두 위험 행에서 한 번도 suspend 하지 않았고(기본과 같은 값), RTT 150–600 ms 의 무제한·10 Mbit 행에서는 suspend 의 이득을 거의 다 얻었다.
- **실제 Windows 11(26300)은 RDPGFX_START_FRAME_PDU.timestamp 에 모든 프레임 0 을 넣는다** [측정]. auto 는 이 타임스탬프로 대기 지연을 재므로 **Windows 에서는 절대 suspend 하지 않는다**(= 오늘과 같은 동작, 안전하지만 이득 없음). Windows 용으로는 다른 신호가 필요하다(§5).
- 클라이언트 지터 완충(≤1 프레임)은 **권하지 않는다**(§7): 문제가 지터가 아니라 빠진 프레임이고, suspend 상태의 도착 간격은 이미 sd ≈ 1 ms 다.

## 1. 메커니즘

### 1.1 사양 (MS-RDPEGFX)
- **RDPGFX_FRAME_ACKNOWLEDGE_PDU (2.2.2.13)** [문서](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpegfx/0241e258-77ef-4a58-b426-5039ed6296ce): EndFrame 에 대한 응답으로 보낸다(클라이언트가 빠지기로 하지 않은 한).
  - `queueDepth` = **클라이언트에 쌓여 아직 처리하지 않은 그래픽 메시지의 바이트 수**(프레임 수가 아님). 0 = `QUEUE_DEPTH_UNAVAILABLE`, 0xFFFFFFFF = `SUSPEND_FRAME_ACKNOWLEDGEMENT`. 다시 켜기: EndFrame 에 대한 ACK 를 `queueDepth` 0…0xFFFFFFFE 로 보내면 된다(사양에 명시).
  - `totalFramesDecoded`: 연결 이후 디코드한 프레임 수.
- **Unacknowledged Frames (3.2.1.2)** [문서](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpegfx/5bd8ea57-60b9-4488-a21d-b93671102bbe): 서버는 EndFrame 을 보낸 프레임 ID 를 목록에 넣고 ACK 로 뺀다. **목록이 몇 개일 때 멈추는지(창 크기)는 사양에 없다.** Windows 의 값과 queueDepth 바이트 사용법도 공개 문서에 없다.
- **RDPGFX_QOE_FRAME_ACKNOWLEDGE_PDU (2.2.2.21)** [문서](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpegfx/17aaf205-23fe-467f-a629-447f428fdda0): caps ≥ 10.0, "정보·디버깅 목적으로만". 흐름 제어 입력이 아니므로 후보 (e) 는 재지 않았다.
- **RDPGFX_START_FRAME_PDU.timestamp (2.2.2.11)**: 서버 UTC 시각(ms 10비트 | 초 6 | 분 6 | 시 10). shadow 는 실제 시각을 넣는다 [코드 `vendor/FreeRDP-udp/server/shadow/shadow_client.c:2057-2059`]. **Windows 11 은 0** [측정 §4].

### 1.2 FreeRDP 클라이언트 (vendor/FreeRDP 3.34.2)
- `rdpgfx_recv_end_frame_pdu` [코드 `channels/rdpgfx/client/rdpgfx_main.c:1600-1700`]: `context->EndFrame`(gdi surface→primary 복사, `naru_end_paint`→렌더러 upload)을 동기로 끝낸 뒤 ACK. `queueDepth = QUEUE_DEPTH_UNAVAILABLE`. `/gfx:frame-ack:off`(`FreeRDP_GfxSuspendFrameAck`)는 첫 프레임에 SUSPEND 한 번, 세션 내내 되돌릴 수 없음. QoE ACK 는 `FreeRDP_GfxSendQoeAck` 일 때만(Naru 는 안 켬).
- `OnOpen(context, &do_caps_advertise, &do_frame_acks)` [코드 `rdpgfx_main.c:2804-2808`]: 응용이 rdpgfx 의 ACK 를 끄고 `context->FrameAcknowledge`(`rdpgfx_main.c:3074`)로 직접 보낼 수 있다 → 엔진 패치 불필요.
- 스레드: RDPGFX PDU 는 drdynvc 스레드에서 처리된다. 프로토콜 스레드가 받은 데이터는 drdynvc 메시지 큐(**무한 큐**)를 거친다. 서피스 명령은 도착하는 대로 디코드되므로 EndFrame 시점에 남은 일은 present 뿐이다 → "디코드 전 ACK"(조기 ACK)로 줄일 수 있는 시간은 수 ms 다(측정: 이득 없음, §3.1).

### 1.3 FreeRDP shadow 서버 (시험대) — Windows 가 아니다
- 미확인 프레임 한도 **N = 8** (`SHADOW_GFX_FRAMES_IN_FLIGHT`) [코드 `server/shadow/shadow_encoder.h:31-32`, `shadow_encoder.c:731-743`]. in-flight = 마지막으로 보낸 frameId − 마지막 ACK frameId [코드 `shadow_encoder.c:42-56`]. 한도면 그 라운드를 건너뛰고 손상 영역을 모아 다음에 한 프레임으로 보낸다 [코드 `shadow_client.c:3245-3290`] = 떨어뜨린다.
- `queueDepth` 는 SUSPEND 인지만 본다 [코드 `shadow_encoder.c:51`]. 그 뒤 일반 ACK 가 오면 창이 다시 적용된다(`shadow_client.c:935`). 인코더 리셋(리사이즈)에서도 SUSPEND 상태가 유지된다(`shadow_encoder.c:579-606` 은 queueDepth 를 건드리지 않음).
- fps 상한 ≈ N / (RTT + 서버 인코드 + 클라이언트 처리) [추정, 측정과 일치]: RTT 150 → 47.6(측정 48.5), 300 → 25(25.2), 600 → 13(12.9).
- shadow 는 대역을 보고 비트레이트를 낮추지 않는다(VBR 10 Mbit 고정). 그래서 2 Mbit 행은 "인코더가 망보다 빠른" 최악의 경우다. Windows 는 autodetect 로 낮춘다고 알려져 있다 [추정].
- shadow 의 autodetect 대역 값은 부정확하다: 10 Mbit 링크에서 12–44 Mbit 로 보고 [측정, 로그].

### 1.4 Windows — 문서/측정/추정
- 문서: 창 크기, queueDepth 바이트 사용, SUSPEND 이후 동작 모두 미공개.
- 측정(§4): StartFrame timestamp = 0(모든 프레임). SUSPEND 를 보내도 연결·화면은 정상(정적 화면 12 s). autodetect: RTT 는 relay 지연을 정확히 반영(+150 ms → 152–155 ms), 대역은 512 kbit/s → 5.3–9.5 Mbit/s 로 바뀜.
- **모르는 것**: Windows 에 ACK 창이 있는지, 있으면 N 이 얼마인지(움직이는 화면이 필요해 못 쟀다), SUSPEND 를 따르는지, 대역이 좁을 때 스스로 비트레이트를 낮춰 큐를 막는지.

## 2. 구현 (파사드, 엔진 패치 없음)
- `Sources/NaruEngine/naru_frameack.c` (신규), `naru_internal.h`(`naru_frameack_state`, 정책 상수, 세션 필드 1개), `naru_session.c` 두 줄(`/naru-frameack:` 인자 소비, 채널 연결 훅), `naru_stats.c` 한 줄(`naru_frameack_refresh`), `include/NaruRDP.h`(통계 4필드 append + `NARU_FRAMEACK_MODE_*`), `Tools/naru-probe/main.swift` 통계 줄에 `fack=정책/모드 sw= q=`.
- 정책: `/naru-frameack:off|ack|early|suspend|auto`(`/naru-av1:` 과 같은 방식). 환경 변수 `NARU_FRAMEACK` 가 우선(킬 스위치 `NARU_FRAMEACK=off`). 기본은 `NARU_FRAMEACK_DEFAULT_POLICY`(지금 OFF). FreeRDP 의 `/gfx:frame-ack:off` 가 있으면 무조건 off.
  - `off`: 아무 래퍼도 걸지 않는다. **꺼짐일 때 동작은 이전과 같다**(통계 필드만 0/엔진 모드로 채워짐).
  - `ack`: 같은 ACK 를 파사드가 보냄(대조군; off 와 같은 결과 확인: RTT150 48.4 대 48.5 fps).
  - `early`: gdi EndFrame 전에 ACK. `queueDepth` 는 0(UNAVAILABLE) — 사양상 바이트 수인데 drdynvc 큐가 공개 API 로 보이지 않고, shadow 는 값을 무시하며 Windows 의 사용법은 미공개라 "진실한 queueDepth"(후보 c)는 정직하게 만들 수도, 효과를 잴 수도 없었다.
  - `suspend`: SUSPEND 한 번(사양대로 그 뒤로 ACK 없음).
  - `auto`: 평소 ACK. 2 s 동안 모두 참이면 SUSPEND — 서버 보고 **base RTT** ≥ 80 ms(base 가 없으면 평균; 평균은 큐로 부풀어 RTT 50 링크를 89 ms 로 보고한 측정 때문), 서버 보고 대역 ≥ 8 Mbit/s(0 = 모름은 통과), 대기 지연 p90(최근 32프레임) ≤ 25 ms, 클라이언트 처리 부하 ≤ 50 %, 서버 타임스탬프가 쓸 만함(0 이 아닌 값이 80 % 넘게), 백오프 아님. 최근 12프레임의 대기 지연 **최솟값** > 40 ms, 부하 > 80 %, base RTT < 50 ms, 타임스탬프 불량 중 하나면 즉시 ACK 로 돌아감(사양의 opt-back-in). 대기·부하 때문이면 백오프 20 s → 두 배씩 최대 5 min.
    - 대기 지연 = (drdynvc 스레드가 StartFrame 을 꺼낸 로컬 UTC − 서버 타임스탬프) − 그 값의 10–20 s 최솟값. 망 큐와 클라이언트 채널 큐를 함께 본다(LEDBAT 식).
    - 프레임 ID 가 되돌아가면(그래픽 리셋) SUSPEND 를 다시 알린다(서버가 잊었을 수 있음).
- HUD/통계(`naru_stats`, 4차 개정): `frame_ack_policy`, `frame_ack_mode`(0 엔진 / 1 Naru ACK / 2 SUSPEND), `frame_ack_switches`, `frame_queue_ms`(마지막 프레임의 대기 지연; 서버 타임스탬프가 없으면 의미 없음 — Windows 에서는 1 s/s 로 증가하는 값이 보인다, §4).
- 시험용: `NARU_FRAMEACK_TEST_SLOW_MS`(EndFrame 뒤 지연 주입, 정책이 off 가 아닐 때만 걸림), 임계값 env `NARU_FRAMEACK_RTT_ON/RTT_OFF/BW_MIN/Q_ON/Q_OFF`. WLog 태그 `com.naru.frameack`(INFO: 전환, DEBUG: 프레임별 타임스탬프).

## 3. 시험대 행렬 (shadow + `build/research-engine/relay2.py`, TCP)
조건: 1080p60. small = 1024×256 안의 막대(데스크톱형, 소프트웨어 저지연 인코더, 60 fps), full = 전체 화면 움직임, bar = 반 화면 막대(둘 다 **하드웨어 인코더**: 소프트웨어 인코더는 full 에서 프레임을 버려 AVC444 화면이 깨지고 시각 행이 멈춰 지연값이 무효였다 — 첫 실행을 버린 이유). full 은 인코더가 21–40 fps 로 제한해 fps 비교에는 약하고 지연·누적 비교에 쓴다. 각 셀 1회(15–45 s, 앞 4 s 제외). 이 Mac 에 다른 에이전트 부하가 있어 단발 이상값이 있다(auto 가 ACK 모드에 머문 셀은 off 와 같은 코드다 — 그런 셀의 차이는 잡음).
지표: fps, 도착 간격 p50/p95/max·표준편차, 지연(테스트 패턴 시각 행 → 클라이언트 콜백, 같은 시계) p50/p95/p99, drift(마지막 25 % 중앙값 − 처음 25 %), 250 ms 넘는 정지, 서버→클라 MB, 클라이언트 최대 RSS.
원자료: `build/frameack-tests/out/{rtt,bw,loss,slow}.{md,json}`, `out/raw/`.

### 3.1 RTT (무제한 대역)
(small 은 §0 표.) `early`(조기 ACK)는 이득 없음: RTT150 48.2, RTT300 24.6, RTT600 13.3 fps(off 와 같음) — ACK 경로에서 뺄 수 있는 클라이언트 시간이 수 ms 라서.
full/bar(인코더 제한, ACK 창에 닿지 않음): RTT 0–300 에서 세 정책 모두 21–22 fps·지연 동일. RTT 600 full: off 12.7 fps·정지 13회, suspend 22.3·0회, auto 20.6·0회. bar RTT 300: off 24.7 fps·간격 p95 170 ms, suspend 44.8·28, auto 45.7·23.5.

### 3.2 대역 제한 (relay 공유 큐, 최대 ≈4 MB = 깊은 버퍼)
| 셀 | off fps · 지연 p50/p95 · drift · 정지 | suspend | auto |
|---|---|---|---|
| small 10M RTT150 | 47.1 · 93/104 · −1 · 0 | 58.0 · 88/99 · 0 · 0 | 59.9 · 88/89 · 0 · 0 |
| small 10M RTT300 | 25.4 · 169/178 · 0 · 0 | 60.0 · 162/163 · 0 · 0 | 59.0 · 162/172 · −1 · 0 |
| small 2M RTT150 | 48.7 · 93/102 · 1 · 0 | 59.6 · 89/91 · 0 · 0 | 48.6 · 94/102 · 0 · 0 (대역 문턱으로 suspend 안 함) |
| small 2M RTT300 | 25.3 · 165/174 · −3 · 0 | 60.0 · 163/165 · 0 · 0 | 25.4 · 168/177 · 1 · 0 (같음) |
| full 10M RTT50 | 31.2 · 77/88 · 1 · 0 | 30.1 · 70/93 · **23** · 0 | 21.6 · 90/94 · −1 · 0 (평균 RTT 89 로 오판해 suspend — base RTT 로 고침, 재측정 안 함) |
| full 10M RTT150 | 21.5 · 140/144 · 0 · 0 | 22.5 · 140/145 · −6 · 0 | 40.8 · 119/130 · 2 · 0 |
| full 10M RTT300 | 22.4 · 205/218 · 0 · 0 | 28.7 · 204/217 · 3 · 0 | 34.8 · 197/211 · 8 · 0 |
| **full 2M RTT50** | 11.8 · 658/703 · −7 · 0 | 11.6 · **16 139/23 544 · +16 532 · 97회(24.5 s)** | 12.0 · 641/696 · 7 · 0 |
| **full 2M RTT150** | 11.8 · 608/659 · −29 · 0 | 11.8 · **14 621/21 730 · +14 024 · 79회** | 11.8 · 601/665 · −29 · 0 |
| **full 2M RTT300** | 12.1 · 518/566 · −1 · 0 | 11.7 · **11 514/17 901 · +11 004 · 56회** | 11.8 · 529/575 · 6 · 0 |
(full 10M 의 fps 차이는 하드웨어 인코더의 실행마다 다른 출력률 탓이 크다 — 바이트도 18–33 MB 로 다르다. 지연 열이 신뢰할 지표.)

### 3.3 손실 (relay2 의 TCP 손실 모형: 머리 막힘, 실제 TCP 보다 낙관적)
| 셀 | off | suspend | auto |
|---|---|---|---|
| 1 % RTT50 | 59.8 fps · 38/41 | 60.0 · 37/43 | 59.9 · 37/41 |
| 1 % RTT150 | 45.7 · 91/122 · 정지 1 | 59.9 · 88/**213** · 1 | 49.8 · 88/166 · 1 |
| 5 % RTT50 | 48.1 · 45/117 | 60.0 · 39/130 | 56.1 · 38/153 (ACK 모드, 잡음) |
| 5 % RTT150 | 36.4 · 93/263 · 3 | 58.6 · **173/520** · 2 | 37.3 · 93/251 · 2 (suspend 안 함) |
읽기: 손실에서 suspend 는 fps 를 올리지만 지연 꼬리를 키운다(창이 없으니 머리 막힘 뒤에 더 많이 쌓인다). auto 는 5 % RTT150 에서 대기 신호로 suspend 를 피했다. 1 % RTT150 에서는 들어갔고 p95 가 off 보다 44 ms 나빴다 — **auto 의 유일한 "기본보다 나쁜" 셀**(단발, 꼬리만). UDP 는 재지 못했다(범위 축소).

### 3.4 느린 클라이언트 (EndFrame 마다 25 ms 주입 = 최대 40 fps 처리)
| 셀 | ack(기준) | suspend | auto |
|---|---|---|---|
| full RTT50 | 21.7 fps · 74/76 | 29.2 · **7 534/13 708 · drift +10 101 · RSS 155 MB** | 28.7 · 215/230 · RSS 131 |
| full RTT150 | 29.6 · 168/180 | 22.2 · 124/265 · RSS 138 | 28.4 · 161/175 |
(`off` 행은 지연이 주입되지 않아 기준이 아니다 — 주입은 파사드 훅 안에 있다.) suspend 에서 클라이언트가 병목이면 drdynvc 큐가 무한히 커진다(지연·메모리). auto 는 suspend 하지 않았고 창 8개 만큼(≈200 ms)으로 유계였다. 인코더 출력률이 실행마다 달라 ack 와 auto 의 차이는 비교 불가.

### 3.5 재지 못한 것 (범위 축소로 중단)
UDP(RDP-UDP2) 행, 120 s 누적 시험, 세션 중 대역 하락 시험(`fa_switch.py`, 스크립트만 있음), 리사이즈 중 SUSPEND 유지(`fa_resize.py`, 스크립트만 있음).

## 4. 실제 Windows (21:04–21:07, 정적 화면, 읽기 전용, 입력 없음, 연결 7회 각 ≈12 s)
`build/frameack-tests/out/winhost-idle.txt`, `winhost-idle-*.log`(암호 가림). relay_remote.py 로 TCP 에만 지연 추가.
- **StartFrame.timestamp = 0x00000000, 모든 프레임** (DEBUG 로그 `start ts=0x00000000`). 그래서 `frame_queue_ms` 는 1 s/s 로 자라는 무의미한 값이 되고, auto 는 "타임스탬프 불량"으로 suspend 하지 않는다.
- SUSPEND 를 보내도 세션·화면 정상(RTT+150, 12 s). 정적 화면(시계·커서, 2–6 fps)이라 fps 이득은 판단 불가.
- autodetect: 연결 직후 rtt=400 ms·bw=512 kbit/s(초기값), 이후 RTT 152–155 ms(=Tailscale ≈1–2 ms + relay 150), bw 5.3–9.5 Mbit/s.
- 21:07 이후 실기 세션 없음(오케스트레이터 중지 지시).

## 5. 결정과 Windows 용 정책
- **지금 기본값: off 유지**(오케스트레이터 결정과 같다). Windows 에서 auto 는 무해하지만 효과가 없고, suspend 는 저대역·느린 클라이언트에서 지연이 무한히 쌓인다는 것이 측정됐다.
- **FreeRDP 계열 서버(타임스탬프 있음)**: `auto` 는 기본으로 켜도 안전하다고 판단한다 — 위 행렬에서 기본보다 나빠진 것은 손실 1 %·RTT150 의 p95 꼬리 하나(단발)였고, 높은 RTT 에서 fps 1.2–4.7배.
- **Windows 에서 쓸 수 있는 정책(제안, 미구현)**: 타임스탬프 대신 **autodetect RTT 의 부풀음**을 대기 신호로 쓴다. Windows 는 세션 중 RTT 를 계속 재고(측정: 매 초 갱신), RTT 측정 PDU 는 같은 TCP 스트림을 타므로 송신 큐가 차면 평균 RTT 가 올라간다. 규칙: base RTT ≥ 80 ms 이고 (평균 − base) ≤ 20 ms 가 3 s 이상이면 suspend, (평균 − base) > 40 ms 이거나 클라이언트 부하 > 80 % 면 즉시 ACK 복귀 + 백오프(같은 상수). 이 신호는 RTT 측정 주기만큼 늦으므로(≈1 s), 그 사이 쌓일 수 있는 양(대역 초과분 × 1 s)이 Windows 의 비트레이트 적응으로 막히는지 실기로 확인해야 한다.
- 구현 위치: `naru_frameack_refresh`(프로토콜 스레드, 0.5 s)에서 `ad->netCharAverageRTT`/`netCharBaseRTT` 를 받아 `q` 대신 쓰는 분기(`clock_ok` 가 거짓일 때만). 30줄 정도.

### 실제 호스트에서 켜기 전에 오케스트레이터가 할 확인 (순서대로, 매번 읽기 전용·한 세션·-clipboard)
1. **Windows 에 ACK 창이 있는가**: 사용자 세션에서 스크롤 콘솔(interpolation.md §7l 의 PowerShell 한 줄)을 띄운 뒤, `build/frameack-tests/winhost-frameack.sh scroll <콘솔 시작 후 초>` (≈60 s, LOCK 한 번). 단계: RTT+150 off / suspend / auto, RTT+300 off / suspend. 판정: off 의 fps 가 RTT 를 늘릴 때 떨어지고(예: 85 → <50) suspend 에서 회복되면 창이 있다. 떨어지지 않으면 Windows 에는 이 기능이 필요 없다 → 기본 off 로 끝.
2. 창이 있으면 **SUSPEND 를 따르는지**: 1 의 suspend 단계 fps 가 RTT 무관하게 콘솔 속도에 가까운지.
3. **좁은 대역에서 Windows 가 스스로 막는지**: 같은 스크롤에 `relay_remote.py … 75 2000`(RTT 150, 2 Mbit/s) 으로 off 와 suspend 를 각 20 s. 판정: suspend 에서 자신의 HUD `rtt`(평균)가 계속 오르면(>1 s) Windows 도 쌓는다 → §5 의 RTT 부풀음 정책 없이 켜면 안 된다. 오르지 않으면 Windows 가 비트레이트로 막는 것.
4. RTT 부풀음 정책을 구현했다면 3 의 조건에서 auto 가 ≤2 s 안에 ACK 로 돌아오고 그 뒤 HUD rtt 가 base+40 ms 안으로 내려오는지.
5. 리사이즈(Display Control) 한 번 뒤에도 suspend 상태에서 화면이 계속 오는지(Windows 의 그래픽 리셋 후 ACK 기대 여부).
지연 주입 relay 는 이 Mac 의 망 설정을 바꾸지 않는다(사용자 공간 127.0.0.1:35550). 앱(Naru.app)으로 하려면 앱 프로필 대신 위 스크립트의 fa-probe 를 쓴다.

## 6. 저대역 안전성
- ACK 창은 서버의 유일한 역압이다. 창이 있을 때 큐는 N 프레임으로 유계(2 Mbit·10 Mbit 전체 움직임에서 지연 0.5–0.7 s, 늘지 않음). 창을 없애면 TCP 송신 버퍼·라우터 버퍼가 차서 지연이 한없이 는다(측정 +11–16 s / 30 s). 클라이언트가 병목이면 drdynvc 큐(무한)가 차서 메모리도 는다(+26 MB / 40 s).
- auto 의 보호막: (1) 대역 문턱(서버 보고값 < 8 Mbit/s 면 시도 안 함; shadow 의 값은 과대 보고라 믿을 수 없다), (2) base RTT 문턱(< 80 ms 면 이득이 없으니 시도 안 함), (3) 대기 지연 진입 조건(창이 있는 상태에서 이미 큐가 있으면 시도 안 함 — 2 Mbit 행에서 이것이 막았다), (4) 이탈 조건(최근 12프레임 최솟값 > 40 ms: 60 fps 에서 ≈200 ms 안에 감지), (5) 백오프 20 s → 5 min.
- 남은 위험: suspend 중에 내용이 작은 갱신에서 전체 움직임으로 바뀌고 링크가 좁으면, 감지까지 ≈0.2–0.5 s 동안 인코더 초과분이 쌓인다(2 Mbit 에 10 Mbit 인코더면 ≈1–2 s 분량) → 한 번의 지연 튐, 그 뒤 창이 비운다. `fa_switch.py` 가 이 경우를 재는 스크립트다(미실행).

## 7. 지터 완충(≤1 프레임) 권고 — 구현 안 함
`build/frameack-tests/jitter_sim.py` 로 측정된 도착 시각에 "최대 B ms 늦춰 고른 간격으로 내보내기"를 시뮬레이션했다(small, RTT별):
- suspend/auto: 도착 간격 p95 17.6–18.5 ms, sd 0.6–1.2 ms — 이미 고르다. B=16.7 ms 완충은 p95 를 16.7 로 만들지만 평균 +1–11 ms 지연을 더한다.
- off(창 제한): p95 41(RTT150)·211(RTT300)·384 ms(RTT600) — **빠진 프레임**이라 B=33 ms 완충도 p95 를 35·204·376 ms 로밖에 못 줄인다.
결론: 높은 RTT 의 불규칙은 지연 완충이 아니라 원천(ACK 창)을 고쳐야 한다. 보간기에는 suspend/auto 의 원본 간격이 이미 충분히 규칙적이다. 손실 행의 간격 꼬리(최대 300 ms)는 재전송 탓이라 1 프레임 완충으로 가릴 수 없다.

## 8. 다시 돌리기
- 클라이언트: `NARU_BENCH_BIN=$PWD/build/frameack-tests/bin scripts/bench/build-client.sh` (파사드 스냅샷 `build/frameack-tests/naru-src`). 실기용 `build/frameack-tests/mk-probe.sh` → `bin/fa-probe`(입력 없음, 1 s 통계 줄).
- 행렬: `cd build/frameack-tests; SET=rtt|bw|loss|slow|drift|udp python3 fa_matrix.py` (포트 35540/35541; `ONLY=부분문자열`, `APPEND=1`, `SECS=`). 결과 `out/<set>.{md,json}`.
- 대역 하락: `python3 fa_switch.py`(35540/35541), 리사이즈: `python3 fa_resize.py`(35560/35561, `bin2/naru-bench`).
- 지터 시뮬레이션: `python3 jitter_sim.py out/raw/rtt/small/*/timeline.csv`.
- 실기: `build/frameack-tests/winhost-frameack.sh idle|scroll [since]` — **오케스트레이터 허가 후에만**(§5 확인 순서).
- relay2.py 는 원본(`build/research-engine/`)을 그대로 썼다. 원격용 `relay_remote.py` 는 이 폴더에 따로 만들었다.

## Requests (남의 파일 — 내가 고치지 않음)
1. **HUD 행** (`SessionWindowController.swift` 또는 HUD 를 그리는 곳): `frame_ack_mode` 가 2 면 "ACK 꺼짐(높은 RTT)" 등으로, 예:
   `let fack = ["엔진", "ACK", "ACK 중지"][Int(min(st.frame_ack_mode, 2))]`
   `lines.append("프레임 ACK: \(fack)  전환 \(st.frame_ack_switches)" + (st.frame_queue_ms > 0 && st.frame_queue_ms < 5000 ? "  대기 \(st.frame_queue_ms) ms" : ""))`
   (Windows 에서는 `frame_queue_ms` 가 무의미하게 커지므로 5 s 넘는 값은 숨긴다.)
2. **설정**(나중에, 실기 확인 뒤): `ConnectionArguments.swift` 에서 "부드러움 우선" 목표일 때 `/naru-frameack:auto` 를 덧붙이고, 숨은 기본값(UserDefaults `NaruFrameAckPolicy`)이 있으면 그 값을 `/naru-frameack:<값>` 으로 넘긴다. 킬 스위치는 `NARU_FRAMEACK=off`(환경)로 이미 있다.

## 열린 질문
- Windows 의 ACK 창 N, SUSPEND 준수, 저대역 자기 제한(§5 확인 1–3).
- Windows 가 queueDepth 바이트 값을 쓰는지(쓴다면 drdynvc 큐 바이트를 엔진 접근자 패치로 노출하는 0018 이 의미 있어진다).
- UDP 터널(RDP-UDP2)에서의 행동 — 지연 기반 혼잡 제어가 따로 있어 결과가 다를 수 있다.
- base RTT 문턱으로 바꾼 뒤의 full 10M RTT50 재측정, 대역 하락·리사이즈 시험(스크립트만 있음).
