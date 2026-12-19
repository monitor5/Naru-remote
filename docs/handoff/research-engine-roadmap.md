# Naru 엔진 연구: 끊김·렉·가벼움 로드맵 (정성 평가 + 측정)

작성 2026-12-17 19:30 KST. 코덱(HEVC/AV1)은 다른 에이전트 몫이고, 여기서는 **엔진**(안정성, 나쁜 망에서의 지연, 메모리·CPU)만 다룬다. `Sources/`, `patches/`, `scripts/`, `vendor/`, `Frameworks/`는 건드리지 않았다. 실험물은 모두 `build/research-engine/` 아래에 있다.

표기: **[측정]** 이번에 여기서 잰 값(명령·로그 경로 붙임) · **[코드]** 파일:줄 · **[문서]** URL · **[추정]** 근거는 있으나 재지 않은 판단 · **[기존측정]** 다른 노트에 있는 측정.

## 요약 (반 쪽)

사용자 기준은 "렉 없고, 절대 튕기지 않는다"이다. 지금 엔진은 **TCP가 깨끗이 끊기는 경우는 잘 버틴다.** 0.13–0.15 s 만에 그림이 돌아온다 [기존측정 bench.md reconnect]. 문제는 **깨끗하지 않게 죽는 경우**다.

1. **반쯤 죽은 연결(데이터만 안 오는 TCP)은 영원히 "연결됨" 상태로 얼어 있다.** 6 s에 중계기가 전달을 멈추자 39 s 넘게 fps 0으로 `connected`였다 [측정]. FreeRDP는 Heartbeat PDU 지원을 서버에 광고하지만(`settings.c:1059`) 받은 heartbeat로 아무것도 하지 않는다(`heartbeat.c:47`, 콜백 NULL). 앱에도 수신 무음 감시가 없다.
2. **재연결 시도 하나가 멈추면 끝없이 멈춘다.** TCP는 붙었는데 서버가 말이 없는 경우, 시도 1이 144 s 동안 끝나지 않았다 [측정]. 재연결 시도별 마감 시간이 없다.
3. **UDP 경로가 죽으면 16.5 s 동안 화면이 언다.** 그 뒤 재연결된다 [측정 22.5 s−6 s]. 세션 안에서 TCP로 되돌아가는 길은 없다(`multitransport.c:575–597`). 오늘부터 UDP가 기본값이므로 이것이 기본 경험이다.
4. **망 변경·잠자기 처리가 전혀 없다.** `NWPathMonitor`, sleep/wake 알림을 한 줄도 쓰지 않는다 [코드 grep 0건]. 재연결은 20회 시도 뒤 포기한다. 서버가 거부하면 97 s [측정], 응답이 없으면 약 6.4 min [추정]. 그다음은 사용자가 "다시 연결"을 눌러야 한다.
5. **UDP를 켜고 UDP를 안 주는 FreeRDP 계열 서버에 붙으면 3 s를 기다린다** [오케스트레이터 측정, 코드로 원인 확인]. Windows는 기다리지 않을 것이다 [추정, 근거 §1.6].
6. **렉:** RTT 150 ms에서는 프레임 ACK 흐름 제어 때문에 fps가 60에서 47.7로 떨어진다. ACK를 끄면 60이다 [측정]. 손실 1–5 %에서는 FreeRDP의 RDP-UDP가 (모형) TCP보다 나빴다. 5 % 손실에서 UDP 37.6 fps, 250 ms 넘는 정지 11회(합계 3.2 s), TCP 56.8 fps, 정지 0회 [측정; TCP 손실은 모형이라 낙관적]. 앱의 "AVC420" 코덱 설정은 caps 10.x에서 AVC444를 막지 못한다 [측정+코드].
7. **가벼움:** 연결만 된 1080p 유휴 세션의 엔진 CPU는 0.9 % [측정]. 남은 큰 몫은 research-rust.md §5 A(Progressive/RFX 잠금 경합), D(이중 버퍼 따라잡기 복사), F(VT 보간 캐시 +120 MB 상주)다. 숨긴 창은 서버 출력 억제와 디스플레이 링크 정지가 이미 동작한다. 다만 클립보드 0.4 s 폴링 같은 앱 타이머는 계속 돈다 [코드].

**순서:** ① 생존 감시(무음 감지 + 재연결 시도 마감) → ② 망·잠자기 인지 재연결과 "포기하지 않는" 정책 → ③ UDP 정지 시 빠른 TCP 강등 → ④ 3 s 멀티트랜스포트 정지 제거 → ⑤ 높은 RTT의 ACK 흐름 제어. 그 뒤에 가벼움(A·D·F). 모든 패키지는 `build/research-engine/relay2.py` 기반의 sudo 없는 나쁜 망 행렬과 소크 시험으로 검증한다(§4.2, §4.3).

### 작업 패키지 표

| # | 패키지 | 목표 | 손댈 곳 | 검증 | 위험 | 규모 | 승인 |
|---|---|---|---|---|---|---|---|
| WP0 | 나쁜 망 시험대 상설화 | 아래 모든 WP를 sudo 없이 재현 | `build/research-engine/{relay2.py,stall-test.sh,impair_matrix.py}` → `scripts/bench/` 편입 | 이 문서 §4.2 행렬 재실행 | 낮음 | S | `scripts/` 편입은 오케스트레이터 |
| WP1 | 생존 감시 | 반쯤 죽은 연결을 ≤10 s 안에 재연결로 전환 | `naru_session.c`(heartbeat 콜백, 수신 바이트 타이머) | `stall-test.sh` 정지 → reconnecting ≤10 s | 오탐(서버가 진짜로 조용할 때) | M | 없음 |
| WP2 | 재연결 시도 마감 + 자체 재연결 루프 | 시도 하나가 20 s를 넘지 않음 | `naru_session.c` `naru_thread_main`, `client_auto_reconnect_ex` 대체 | kill+정지 시나리오에서 시도가 20 s마다 갱신 | 중(취소·자격증명 오류 분기) | M | 없음 |
| WP3 | 망·잠자기 인지 | 깨어나거나 경로가 바뀌면 즉시 재연결, 망이 없으면 "망 대기"로 무기한 | `RDPSession.swift`, `SessionWindowController.swift`, 새 `NetworkWatcher.swift` | 단위 테스트 + 사용자 실기(잠자기, Wi-Fi 전환) | 중 | M | 실기 시험은 사용자 |
| WP4 | UDP 정지 시 빠른 강등 | 16.5 s 정지를 ≤5 s로, 이후 이 세션은 TCP 고정 | `naru_session.c`(터널 바이트 감시) + 선택: 엔진 패치 | `udp-blackhole` 시나리오 | 중 | M | 기본값 정책은 사용자 |
| WP5 | 3 s 멀티트랜스포트 정지 제거 | UDP 미제공 서버에서도 연결 ≤0.2 s | 엔진 패치(`multitransport.c` 클라이언트 요청 처리) 또는 앱 정책 | 오케스트레이터 재현 명령 | 낮음 | S | 엔진 패치 번호 배정 |
| WP6 | 프레임 ACK 흐름 제어 | RTT 150 ms에서 60 fps 유지, 저대역에서 지연 폭주 없음 | 엔진 패치(rdpgfx `queueDepth`/조기 ACK) 또는 옵션 | `ack_test.py` + 실기 RTT | 중(서버 과송신) | M | 실기 시험 |
| WP7 | 저대역 코덱 실효화 | "AVC420" 설정이 실제로 AVC420 | `ConnectionArguments.swift`(caps filter) | 행렬 3 Mbit 케이스 codec 열 | 낮음 | S | 없음 |
| WP8 | 패치 0012: Progressive/RFX 타일 dispatch | Progressive CPU·지연 감소 | `progressive.c:1845`, `rfx.c:1080` (0004 방식) | decbench + bench progressive 행 | 낮음(0004 선례) | S–M | 엔진 재빌드 |
| WP9 | 복사 줄이기(D부터) | 프로토콜 스레드 복사 절반 | `MetalRenderer.swift:1002–` | interp exact·mirror_diff 0 유지 | 중 | M | 없음 |
| WP10 | 보간 메모리(F→E) | 보간 끈 뒤 120 MB 회수, 4K 출력 텍스처 축소 | `Interpolation/**` | footprint 측정 | 중 | M–L | 없음 |
| WP11 | 숨김·유휴 비용 | 숨긴 창에서 앱 타이머 0 | `SessionWindowController.swift` 타이머들 | `powermetrics` 대신 `top -l` 앱 CPU | 낮음 | S | 없음 |
| WP12 | 소크 시험 | "8시간, 잠자기 10회, 망 끊김 30회, 끊김 0회" 통과 | 새 스크립트 + 실기 | §4.3 | — | M | 실기는 사용자 |

---

## 0. 이번에 한 측정과 환경

- 서버: `scripts/test-gfx-server.sh`(FreeRDP 3.34.2 shadow + 테스트 패턴). 포트 35200(720p 30 fps AVC420, UDP), 35220(1080p 1 fps), 35210·35230(벤치, 1080p 60 fps, 저지연 인코더). 모두 내가 시작했고 pid로 종료했다(`build/research-engine/out/server*.pid`).
- 클라이언트 두 종류:
  - `.build/debug/naru-probe`: 현재 파사드에 엔진 0001·0003–0011. 끊김 시험과 유휴 시험에 썼다.
  - `build/bench/bin/naru-bench`(05:07 빌드, **0004 이전 엔진**, 재연결 폭주 방지 이전 파사드 스냅샷): 행렬에 썼다. 지연과 전송 동작은 유효하다. **CPU 열은 0004 이전 값이므로 쓰지 말 것.**
- 망 손상 도구 `build/research-engine/relay2.py`. `scripts/bench/relay.py`를 확장한 사용자 공간 중계기라 sudo가 필요 없다.
  - 기존 기능(지연, UDP 손실·차단, TCP 절단)에 다음을 더했다.
    - `tcp_stall`: 닫지 않고 전달만 멈춘다.
    - `rate_kbps`/`queue_ms`: 서버→클라이언트 공유 대역폭과 UDP 큐.
    - `tcp_loss`: TCP 손실 모형.
  - 한계 [코드 relay2.py 머리말]:
    - TCP 손실은 바이트를 버릴 수 없어서 "머리 막힘" 모형으로 흉내 낸다. 손실 1회마다 스트림을 RTT+5 ms 멈추고, 10 %는 max(200 ms, 2 RTT) 멈춘다. 혼잡 창 축소가 없으므로 실제 TCP보다 **낙관적**이다.
    - 중계기의 커널이 ACK를 대신 보내므로 `tcp_stall`은 "앱 데이터가 안 오는 상태"를 흉내 낼 뿐이다. 커널 수준 경로 소멸(ACK도 없음)은 흉내 내지 못한다. 그쪽은 TCP keepalive가 잡는다(§1.1).
  - 대역폭 큐는 TCP 쪽에서 최대 64×64 KB가 쌓일 수 있다. 3 Mbit TCP 지연값에는 이 큐 탓의 과장이 들어 있다.
- 기존 측정(bench.md `impair`, `impair_ll`, `udp_death`, `reconnect`)은 같은 방식의 중계기로 만든 것이다. 지연은 고정 지연이고 지터·대역 제한은 없었다. 손실은 UDP 1 %만 쟀다. 측정된 조합은 RTT 0/20/50 ms × {TCP, UDP} + UDP 1 % 손실(RTT 0/50)이다. **TCP 손실, 5 % 손실, RTT 150 ms, 대역 제한은 측정된 적이 없었고, 이번에 처음 쟀다.**

---

## 1. 끊김 목록 (Disconnect inventory)

### 1.1 타임아웃 일람

| 항목 | 값 | 출처 | 비고 |
|---|---|---|---|
| TCP 연결 | 15 000 ms (`TcpConnectTimeout`) | [코드] `libfreerdp/core/settings.c:1375`, `nego.c:421` | 시도당 적용 |
| TCP keepalive | 유휴 5 s, 간격 2 s, 3회 → ≈11 s | [코드] `settings.c:1370–1373`, `tcp.c:1065–1095`(macOS는 `TCP_KEEPIDLE`=`TCP_KEEPALIVE`, `tcp.c:65`) | **보낼 데이터가 남아 있을 때는 동작하지 않는다**(BSD keepalive 의미) [추정] |
| `TcpAckTimeout` | 9 000 ms | [코드] `settings.c:1374` | (a) `TCP_USER_TIMEOUT`은 **macOS에 없어 적용되지 않는다**: SDK `netinet/tcp.h`에 없음 [측정 grep], `tcp.c:1110` `#ifdef`. (b) 쓰기 무진행 마감 `transport.c:1240`. (c) 활성화 대기 `connection.c:249` |
| 재전송 포기 (커널) | macOS 기본, 수 분 | [추정] `TCP_RXT_CONNDROPTIME`을 아무도 설정하지 않음 [코드 grep] | 입력을 보내는 중에 경로가 죽으면 이것이 걸린다 |
| "BIO_read retries exceeded" | 타임아웃 아님 | [코드] `transport.c:818` | errno 0인 BIO 실패를 이렇게 로그한다. 곧 전송 오류 → 재연결 |
| Heartbeat | 서버가 period/count1/count2를 보냄 | [코드] `heartbeat.c:24–55`, 광고 `settings.c:1059`·`gcc.c:1059` | **클라이언트 감시 없음**. `ServerHeartbeat` 콜백은 공개 구조체(`include/freerdp/heartbeat.h:33–37`, `instance->heartbeat`)라 파사드에서 걸 수 있다 |
| RDP-UDP 피어 무응답 / 스트림 정지 | 16 500 ms | [코드] `rdpudp.c:270–274, 305`, keepalive 4 000 ms | 터널 실패 → 연결 종료 → 재연결 |
| UDP SYN | 1 000 ms × 3 | [코드] `rdpudp.c:234–235, 2917–2923` | §1.6의 3 s |
| 터널 종료 후 재연결 전 쉼 | 2 000 ms | [코드] `connection.c:801, 813–818` | |
| 재연결 시도 간격 | 0.5, 0.5, 2, 2, 2, 그 뒤 5 s | [코드] `naru_session.c:816–820` | |
| 재연결 시도 수 | 20 (프로필 기본) | [코드] `ConnectionProfile.swift:561`, `ConnectionArguments.swift:26`, `naru_session.c:1075` | 성공하면 0으로 리셋 `rdp.c:1954` |
| 재연결 폭주 방지 | 10 s 안에 다시 죽으면 카운트, 4회면 포기(2/4/8 s 대기) | [코드] `naru_session.c:897–978` | 포기 시 `unstable` |
| 재연결 시도 1회 마감 | **없음** | [측정] §1.3 | |
| 앱 수신 무음 감시 | **없음** | [측정] §1.2 | `WaitForMultipleObjects(..., INFINITE)` `naru_session.c:936`. 단 500 ms 통계 타이머가 깨운다 |

### 1.2 반쯤 죽은 TCP (데이터만 끊김) — **가장 위험**

- 재현: `build/research-engine/stall-test.sh tcponly-stall-forever tcp-only 45 6 0 0` (서버 35200, 중계 35201)
- 결과 [측정, `build/research-engine/out/stall/tcponly-stall-forever/probe.out`]: 6 s에 정지한 뒤 45 s까지 상태는 `connected`, `fps=0.0`, `in=55290`에서 고정. reconnecting으로 가지 않았다.
- 사용자가 보는 것: 마지막 화면이 멈춘 채 오버레이가 없다. 입력은 큐에서 소켓으로 나가지만 응답이 없다. "렉"과 구별이 안 되는 무한 정지다.
- 실제로 일어나는 상황 [추정]:
  - Tailscale 경로 전환(DERP ↔ 직결)이나 NAT 재바인딩. 커널이 RST를 받지 못하면 이 상태가 된다.
  - Wi-Fi 절전 뒤 복귀, 서버 쪽 세션 호스트가 멈춘 경우.
  - 클라이언트가 입력을 보내고 있으면 keepalive가 아니라 재전송 포기(수 분)가 적용된다.
- 고칠 것 (WP1):
  - `instance->heartbeat->ServerHeartbeat`를 걸어 period를 기록한다.
  - 500 ms 통계 타이머 안에서 `freerdp_get_stats(inBytes)`(+ 0003의 터널 바이트)가 `max(3×period, 8 s)` 동안 늘지 않으면 `freerdp_set_last_error(CONNECT_TRANSPORT_FAILED)` 후 전송을 끊는다(예: `freerdp_abort_connect_context`는 사용자 취소로 오인되므로 쓰지 않는다. §1.3 참고). 그러면 기존 재연결 경로를 탄다.
  - Windows heartbeat 주기는 실기에서 확인해야 한다. MS-RDPBCGR 2.2.16.1 Heartbeat PDU [문서](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpbcgr/7ee6e8c6-1d0a-4ae7-a3fd-29e3c6d1d1b1)는 period·count1(경고)·count2(재연결)를 정의한다.
  - heartbeat가 오지 않는 서버에서는 "서버가 진짜로 할 말이 없다"와 구별해야 한다. 이때는 무음이 8 s를 넘으면 클라이언트가 가벼운 PDU(예: Refresh Rect 1px, 또는 autodetect가 이미 쓰는 RTT 측정 응답)를 보내 TCP에 미확인 데이터를 만들고, `TCP_RXT_CONNDROPTIME`(macOS 고유, `tcp.h:229`)을 10 s로 설정해 커널이 끊게 하는 2단 방식이 있다 [추정, 측정 필요].

### 1.3 재연결 시도가 멈춤

- 재현: `KILL=1 build/research-engine/stall-test.sh tcponly-kill-then-stall tcp-only 150 6 0 0` (6 s에 TCP 절단 + 이후 전달 정지)
- 결과 [측정, `out/stall/tcponly-kill-then-stall/probe.out`]: 6.05 s에 `reconnecting / attempt 1 of 20`. **150 s까지 시도 1이 끝나지 않았다.** 사용자 취소는 동작했다("Autoreconnect aborted by user").
- 원인 [코드]: `rdp_client_connect` 안의 TLS/NLA/활성화 대기 중 일부에만 마감이 있다(`connection.c:249` 활성화만 9 s). 핸드셰이크 읽기에는 없다. 정확히 어느 단계였는지는 로그 수준이 낮아 확인하지 못했다 [미확인].
- 같은 문제가 UDP 경로 시나리오(§1.4)에서도 보였다. 시도 1이 22.5 s부터 경로가 돌아온 40.1 s까지 매달려 있었다.
- 고칠 것 (WP2): 시도별 20 s 마감. 두 가지 길이 있다.
  1. 파사드가 `client_auto_reconnect_ex`를 쓰지 않고 자체 루프에서 `freerdp_reconnect`를 부른다. 감시 스레드가 마감 시 소켓을 닫는다(`shutdown()`. fd는 `BIO_get_fd`로 얻거나 엔진 접근자 패치). 자체 오류 코드로 사용자 취소와 구별한다.
  2. 엔진 패치로 `transport` 읽기에 핸드셰이크 마감을 넣는다.
  - 1이 패치 없이 가능한지는 fd 접근 방법에 달려 있다 [미확인].
  - `naru_reconnect_keepalive`(`naru_session.c:823`)는 FreeRDP가 별도 스레드에서 주기적으로 부르므로(`client.c:1554–1570`) 마감 판단 위치로는 쓸 수 있다. 단, 거기서 `freerdp_abort_connect_context`를 부르면 `CONNECT_CANCELLED`가 되어 **남은 시도까지 모두 포기한다**(`client.c:1539`). 그래서 그대로 쓰면 안 된다.

### 1.4 UDP 측 채널 상실

- 코드 경로 [코드 `multitransport.c:556–597`]: READY였던 터널이 실패하면 "the UDP tunnel broke down, ending the connection" → `CONNECT_TRANSPORT_FAILED` → 재연결. Soft-Sync는 TCP→UDP 단방향이라 세션 안에서 TCP로 돌아갈 수 없다. READY 전에 실패하면 TCP로 계속 간다.
- 측정:
  - [기존측정 bench.md udp_death] UDP만 차단: 화면 정지 14.7 s(3/3), 이후 TCP로 재연결. 5 s 안에 복구되면 5.5 s 정지 후 UDP 유지.
  - [측정, `out/stall/udp-blackhole-restore40`] 6 s에 TCP 정지 + UDP 차단(경로 전체 사망), 40 s 복구:
    - 22.5 s에 reconnecting (16.5 s 정지)
    - 시도 1이 40.1 s까지 매달림(§1.3)
    - 40.1 s connected, 다시 UDP(RDP-UDP2)
    - 프레임 공백 약 34 s
- 나쁜 망에서의 가능성: 높다 [추정]. Wi-Fi 로밍, 셀룰러 테더링, Tailscale DERP 전환은 UDP 매핑을 먼저 잃는 경우가 많다.
- 고칠 것 (WP4):
  - 터널이 READY이고 GFX가 UDP에 있는데(`tflags` UDP_GRAPHICS) 터널 수신 바이트가 4–5 s 늘지 않는 반면 TCP는 살아 있으면(heartbeat/keepalive), 16.5 s를 기다리지 않고 바로 재연결한다.
  - 이 세션의 나머지는 `SupportMultitransportUdp=FALSE`(= tcp-only)로 다시 붙는다(UDP 실패 기억).
  - UDP의 RDP-UDP2 keepalive가 4 s 간격이므로 2회 놓침(8 s)이 보수적인 하한이다. 그림이 없는 유휴 상태에서는 터널 바이트가 keepalive뿐이라 8 s, 그림이 흐르는 중이면 3 s가 적당하다 [추정].
  - 0003 터널 바이트 접근자는 이미 엔진에 있다.

### 1.5 서버 오류 정보 (지금까지 본 것)

| errinfo | 의미 | 현재 동작 | 출처 |
|---|---|---|---|
| 0x0 (네트워크 끊김) | | 자동 재연결 | [코드] `client.c:1596` |
| ERRINFO_GRAPHICS_SUBSYSTEM_FAILED | 4112×2582 라이브 리사이즈(H.264 한계 밖) | FreeRDP는 재연결 대상으로 본다(`client.c:1591`). 앱은 한계 밖이면 리사이즈 대신 재접속한다 | [기존측정] winhost/README.md, HANDOFF §0f 5/5 |
| 0x2, 0xC | 원격 로그오프 | 창 닫음 | [코드] `SessionWindowController.swift:1177–1181` |
| 0x5 | 다른 클라이언트가 같은 계정에 접속 | 끊김 오버레이(재연결 안 함, 맞음) | [코드] `client.c:1600–1602`, `SessionWindowController.swift:1177` |
| 자격증명 거부 | 재연결 중 비밀번호 변경 | 즉시 포기(계정 잠금 방지, 맞음) | [코드] `client.c:1484–1500, 1530–1538` |
| 유휴·세션 시간 제한(0x3/0x4 등) | Windows GPO | 끊김 오버레이 | [추정] 실기 미관찰 |

디코더 오류: AVC444 깨짐(테스트 서버 인코더 문제)은 끊김이 아니라 화면 손상으로 남았다 [기존측정 bench.md]. GFX 채널 오류가 연결 종료로 번지는 경로는 이번에 따라가지 않았다 [미확인].

### 1.6 3 s 멀티트랜스포트 정지 (오케스트레이터 측정 + 원인)

- 측정 [오케스트레이터]: UDP를 제공하지 않는 시험 서버(`--udp` 없음)에 `/multitransport:udp`로 붙으면 `state: connected`까지 3.07 s 걸린다. tcp-only는 0.08 s, UDP를 제공하는 서버는 둘 다 0.07–0.08 s다.
- 원인 [코드]:
  - 서버의 기본 설정(`SupportMultitransport=TRUE`, flags=UDP_FECR)은 Soft-Sync 없이 Initiate Multitransport Request를 보낸다. Soft-Sync가 없으면 `multitransport_server_request_mode`가 `MT_REQUEST_WAIT`를 돌려준다(`multitransport_server.c:326–333`).
  - 그 결과 서버는 `CONNECTION_STATE_MULTITRANSPORT_BOOTSTRAPPING_RESPONSE`에 머물며(`peer.c:977–1010`) 클라이언트의 응답을 기다린다. **UDP 리스너는 열지 않는다.**
  - 클라이언트는 SYN을 1 s 간격으로 3회 보내고 포기(`rdpudp.c:234–235, 2917–2923`)한 뒤 E_ABORT를 보낸다. 서버 로그의 "Accepting client" → "is activated" 3.0 s 간격이 이것이다. 같은 분석이 udp-stats.md "Why sfreerdp-server --udp did not listen"에도 있다.
  - 클라이언트 쪽에는 동기 대기가 없다. 기다리는 것은 서버다(udp-stats.md, `rdp.c` ~L2217).
- UDP를 제공하지만 UDP 경로가 막힌 실제 Windows [추정]:
  - Windows는 요청을 보낸 뒤 응답을 기다리지 않고 Demand Active로 간다. FreeRDP 서버의 Soft-Sync 경로도 "Mimicking Windows, continue the connection sequence immediately"라는 주석과 함께 그렇게 한다(`multitransport_server.c:340`). 따라서 연결 시간은 늘지 않고 UDP 시도는 배경에서 3 s 뒤 실패한다.
  - 기존 측정 `server-udp/udp-relay-blackholed` 24.7 ms가 이 경우의 FreeRDP 판이다 [기존측정 bench.md].
  - UDP를 정책으로 끈 Windows는 요청 자체를 보내지 않을 것이다 [추정].
  - 즉 3 s 정지는 FreeRDP 계열 서버(xrdp는 별도, FreeRDP shadow, 일부 게이트웨이/프록시)에서만 나타날 가능성이 높다. 실기 Windows에서는 UDP 차단 경로로 확인할 것(사용자 승인 필요: 호스트 방화벽 변경).
- 고칠 것 (WP5, 셋 중 하나):
  - (a) 엔진: 클라이언트가 요청을 받았을 때 서버의 GCC 멀티트랜스포트 플래그에 `SOFTSYNC_TCP_TO_UDP`가 없으면 기다리는 서버로 보고 즉시 E_ABORT한다. UDP는 포기하고 3 s를 없앤다. 서버가 Soft-Sync 없는 레거시라면 UDP의 실익도 적다.
  - (b) 엔진: 레거시 경로에서는 SYN 시도를 1회(1 s)로 줄인다.
  - (c) 앱: 연결 시간이 2 s를 넘고 서버가 UDP를 주지 않은 프로필은 다음부터 tcp-only로 기억한다.
  - (a)가 가장 깔끔하다. 위치는 `multitransport.c` `multitransport_client_request`(~L330–360, 이미 decline 분기가 여러 개 있음).

### 1.7 잠자기·망 변경

- [코드] `Sources/` 전체에서 `NWPathMonitor`, `SCNetworkReachability`, `willSleepNotification`, `didWakeNotification`이 0건이다.
- 깨어난 뒤 [추정]:
  - (a) 서버가 그사이 keepalive로 연결을 정리했다면 첫 읽기/쓰기에서 RST → 즉시 재연결(좋음).
  - (b) NAT 매핑만 사라졌다면 §1.2의 반쯤 죽은 상태 → 무한 정지.
  - (c) UDP를 쓰고 있었다면 16.5 s 정지 후 재연결.
- 포기까지 걸리는 시간:
  - 서버가 거부하는 경우(포트 닫힘): 시도 20회, 97 s 뒤 `disconnected ERRCONNECT_CONNECT_FAILED` [측정 `out/refused/probe.out`]. 시도 간격이 실제로는 지연+0.5 s다.
  - 경로가 없는 경우: 시도마다 15 s 연결 마감이므로 20×15 s + 대기 ≈ 85 s → **약 6.4 min** [추정].
  - 그 뒤 앱은 "다시 연결" 버튼만 남긴다(`SessionWindowController.swift:1011–1023`).
- 재연결은 ARC 쿠키를 쓴다:
  - 서버가 준 `ServerAutoReconnectCookie`를 Client Info에 넣는다(`info.c:588–620`).
  - 재연결 시에는 `SessionHasBeenReconnected`를 설정한다(`connection.c:823`).
  - NLA에서는 저장된 비밀번호로 CredSSP를 다시 한다.
  - 같은 세션으로 돌아가므로 앱 상태는 보존된다 [기존측정 bench.md reconnect: 0.13 s].
- 고칠 것 (WP3):
  - `NWPathMonitor`가 `.unsatisfied`면 시도를 소비하지 않고 "망 대기" 상태로 무기한 대기한다. `.satisfied`로 바뀌거나 인터페이스가 바뀌면 즉시 시도한다.
  - `NSWorkspace.didWakeNotification`을 받으면 수신 무음이 2 s 이상일 때 바로 재연결을 시작한다(WP1의 감시를 가속하는 방식).
  - 포기 조건을 "시도 20회"에서 "망이 있는 상태로 10 min 실패"로 바꾼다.
  - `willSleep`에서는 아무것도 하지 않는다(세션은 서버에 남고 ARC로 돌아옴).
  - Tailscale 경로 변경은 인터페이스 변화 없이 일어날 수 있으므로 WP1이 근본 대책이고 WP3는 가속기다 [추정].

### 1.8 라이브 리사이즈 실패

- [기존측정] 4112×2582 라이브 리사이즈는 Windows가 ERRINFO_GRAPHICS_SUBSYSTEM_FAILED로 끊었다. 지금은 H.264 한계(폭 ≤4096, ≤36 864 MB) 밖이면 재접속으로 처리해 실기 5/5 통과(HANDOFF §0f). 남은 위험:
  - 한계 판정이 모니터 단위라서(multimon.md 949행) 새 배치가 판정을 빠져나가면 같은 오류가 날 수 있다 [추정].
  - FreeRDP가 이 errinfo를 재연결 대상으로 보므로 끊긴 뒤 원래 크기로 자동 재연결된다. 이때 크기가 또 한계 밖이면 폭주 방지에 걸린다 [추정].
  - 대책: 재연결 직전 요청 크기를 다시 판정하는 경로에 회귀 시험을 하나 추가한다(`onscreen-realhost.sh`에 이 케이스).

### 1.9 끊김 요약 표

| 경우 | 나쁜 망 가능성 | 지금 | 생존하게 만드는 변경 |
|---|---|---|---|
| TCP 깨끗한 절단(RST/FIN) | 중 | 0.13–0.15 s 복구 [기존측정] | 유지 |
| TCP 반쯤 죽음 | **높음**(Tailscale·NAT·Wi-Fi) | **무한 정지** [측정] | WP1 |
| 재연결 시도 중 무응답 | 중 | **무한 대기** [측정] | WP2 |
| UDP만 상실 | 높음 | 14.7–16.5 s 정지 후 복구 [측정] | WP4 |
| 경로 전체 상실 후 복구 | 높음 | 16.5 s + 복구까지 매달림 [측정] | WP1+WP2+WP4 |
| 오래 망 없음 | 중(이동 중) | 97 s–6.4 min 뒤 포기 [측정/추정] | WP3 |
| 잠자기 후 | 높음(노트북) | (a)/(b)/(c) [추정] | WP1+WP3 |
| UDP 미제공 FreeRDP 서버 | 낮음 | 3 s 연결 지연 [오케스트레이터 측정] | WP5 |
| 한계 밖 리사이즈 | 낮음 | 재접속으로 처리 [기존측정] | 회귀 시험 |
| 다른 기기의 같은 계정 접속 | 사용자 행위 | 오버레이, 폭주 방지 | 유지 |

---

## 2. 렉 목록 (Lag inventory)

### 2.1 지연 사슬 (측정된 값)

| 구간 | 값 | 출처 |
|---|---|---|
| 서버 인코드 | Windows 미측정. 테스트 서버 HW 21 ms, SW 11 ms @1080p | [기존측정] bench.md |
| 망 | RTT | — |
| 디코드(H.264, VT + Metal 후처리) | 1080p 3.55 ms CPU/프레임, 4K 7.09 ms | [기존측정] perf.md |
| gdi surface → primary 복사 | EndFrame 안(`gfx.c:214–300`) | [코드] |
| `naru_end_paint` → `RDPSession.onFrame` → `MetalRenderer.upload` memcpy | 1080p 0.44 ms, 4K 1.78 ms. GPU가 밀리면 최대 3 ms 대기(`inFlightWaitNanos`, `MetalRenderer.swift:239, 1018–1029`) | [기존측정] perf.md, [코드] |
| **프레임 ACK** | 위 전부가 끝난 뒤 보낸다(`rdpgfx_main.c:1613–1650`, `queueDepth = QUEUE_DEPTH_UNAVAILABLE`) | [코드] |
| 표시 | 디스플레이 링크 1–2 리프레시 + 보간 시 +4…+49 ms | [기존측정] HANDOFF §0f, interpolation.md §5 |
| 입력 | UI가 프레임당 이동 1회로 합치고(`MetalDesktopView`), 2048칸 링이 연속 이동을 합치며(`naru_session.c:428–438`), 프로토콜 스레드가 보낸다(`naru_cmd_drain`, `:560–618`). 활성화 중에는 보류 | [코드] |
| 클라이언트 몫(입력→표시 중) | 1–4 ms | [기존측정] bench.md |

입력은 GFX가 UDP 터널에 있어도 **주 TCP 연결의 fast-path로 나간다** [코드: `freerdp_input_send_*` → fastpath. 터널은 DVC만 옮긴다. udp-stats.md "Option strings"]. 그래서 손실이 있는 망에서 입력은 TCP 머리 막힘을 그대로 겪는다. 커서 모양 갱신도 TCP 쪽이다 [추정].

### 2.2 ACK 기반 서버 페이싱 — 높은 RTT에서 fps를 깎는다

- 서버는 미확인 프레임 수로 속도를 조절한다. 테스트 서버의 한도는 8(`FREERDP_SHADOW_GFX_FRAMES_IN_FLIGHT`, `vendor/FreeRDP-udp/server/shadow/shadow_encoder.c:731–743`). 이론 상한은 8 / (RTT + 클라이언트 처리)이고, RTT 150 ms면 ≈47 fps다.
- [측정, `build/research-engine/ack_test.py`, 1080p60 small, TCP]:

| 경우 | fps | 버린 % | 지연 p50/p95 ms | 프레임 간격 p95 / 최대 ms | 포인터 p50/p95 ms |
|---|---|---|---|---|---|
| RTT 50, ACK 켬(기본) | 60.0 | 0 | 38 / 47 | 25.2 / 27.8 | 81 / 88 |
| RTT 50, `frame-ack:off` | 60.0 | 0 | 39 / 47 | 25.6 / 28.3 | 81 / 90 |
| **RTT 150, ACK 켬(기본)** | **47.7** | **20.5** | 90 / 102 | **61.7** / 77.1 | 188 / 210 |
| RTT 150, `frame-ack:off` | 60.0 | 0 | 89 / 97 | 19.9 / 27.9 | 182 / 188 |

- Windows의 한도와 반응은 다르다. Windows는 `queueDepth`와 QoE ACK를 함께 본다고 알려져 있다 [추정; MS-RDPEGFX 2.2.2.13 RDPGFX_FRAME_ACKNOWLEDGE_PDU [문서](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpegfx/24c1d1f9-a1c4-47cd-8a4d-ae8b0b1d9a68)].
- 낮은 대역폭에서 ACK를 끄면 서버가 망 용량 이상으로 보내 TCP 버퍼가 차고 지연이 폭주할 수 있다 [추정]. 그래서 끄는 대신 아래가 후보다 (WP6).
  - (a) 디코드 큐 깊이를 실제로 보고한다(`queueDepth` = 아직 처리 안 한 프레임 수).
  - (b) EndFrame을 **받는 순간** ACK를 보내고 처리는 뒤에서 한다(렌더러 대기 3 ms와 gdi 복사를 ACK 경로에서 뺀다).
  - (c) RTT가 높고(>100 ms) autodetect 대역폭이 충분할 때만 `frame-ack:off`.
- Windows 실기 RTT를 바꾸며 재야 한다. Tailscale 실제 RTT를 HUD `rtt=`로 먼저 확인할 것.

### 2.3 손실: TCP 머리 막힘 vs UDP

[측정, `SET=loss python3 build/research-engine/impair_matrix.py`, 1080p60 AVC444v2, small 갱신(≈150 kbit/s), 각 1회, `out/matrix-loss.txt`]

| 경우 | fps | 버린 % | 지연 p50/p95/p99 ms | 간격 p95 / 최대 ms | >250 ms 정지 (합 s) | 포인터 p50/p95 ms |
|---|---|---|---|---|---|---|
| tcp RTT50 | 60.0 | 0 | 38/47/48 | 25 / 28 | 0 | 80/89 |
| udp RTT50 | 60.0 | 0 | 38/46/47 | 25 / 27 | 0 | 81/87 |
| tcp RTT50 손실1 %(모형) | 60.0 | 0 | 38/49/93 | 26 / 83 | 0 | 81/91 |
| udp RTT50 손실1 % | 56.1 | 7.7 | 38/92/137 | 25 / 362 | 1 (0.36) | 80/165 |
| tcp RTT50 손실5 %(모형) | 56.8 | 5.0 | 38/149/229 | 33 / 228 | 0 | 83/138 |
| **udp RTT50 손실5 %** | **37.6** | **36.9** | 40/152/175 | **119 / 395** | **11 (3.2)** | 138/280 |
| tcp RTT150 손실1 %(모형) | 42.7 | 28.7 | 90/220/263 | 71 / 212 | 0 | 195/330 |
| udp RTT150 손실1 % | 37.9 | 36.4 | 91/246/321 | 59 / 348 | 5 (1.54) | 193/352 |

읽기:
- 깨끗한 망에서는 UDP와 TCP가 같다. 기존 측정(bench.md 3번)과 일치한다.
- 손실이 있으면 **FreeRDP 서버의 RDP-UDP2 구현**은 손실 복구가 늦다. 재전송이 RTT 단위로 묶여 있어 250–400 ms 정지가 생긴다.
- TCP 열은 낙관적 모형이다. 그래도 차이가 이 정도면 "UDP가 나쁜 망에서 더 낫다"는 가정은 이 시험대에서 근거가 없다.
- Windows 서버의 RDP-UDP(FEC, 손실 복구)는 다르다 [추정]. **실기 Windows에서 손실 있는 경로로 재기 전에는 UDP 기본값의 장점이 증명되지 않았다.**
- 다만 UDP를 끄는 결정은 사용자 승인 사항이다. 오늘 기본값을 켜짐으로 바꾼 이유는 "실기 다중 모니터 시험에서 새 연결이 TCP로만 붙던 것"이었다.
- RTT 150 ms에서 TCP가 28.7 % 버린 것은 §2.2의 ACK 상한(47 fps)과 손실이 겹친 결과다.

### 2.4 대역 제한 (3 Mbit/s)

[측정, `SET=cap MOTION=full FPS=30 python3 build/research-engine/impair_matrix.py`, 1080p30 전체 움직임, 서버 H.264 VBR 10 Mbit/s, `out/matrix-cap.txt`]

| 경우 | fps | 지연 p50/p95 ms | 간격 p95 / 최대 ms | 포인터 p50/p95 ms | 서버→클라 MB(12 s) |
|---|---|---|---|---|---|
| tcp RTT50 무제한 | 23.6 | 322/341 | 45 / 71 | 377/416 | 7.8 |
| udp RTT50 무제한 | 24.1 | 318/333 | 44 / 50 | 372/401 | 8.0 |
| **tcp RTT50 3 Mbit** | 12.7 | **614/653** | 95 / 98 | **673/755** | 4.4 |
| udp RTT50 3 Mbit | 12.6 | 281/354 | 128 / 140 | 339/429 | 4.2 |
| udp RTT50 3 Mbit + 손실1 % | 12.6 | 298/415 | 137 / 514 | 361/448 | 4.1 |

읽기:
- 무제한 행의 지연 300 ms대는 0004 이전 벤치 클라이언트의 디코드 병목이다(CPU 120 %). 현재 엔진에는 해당하지 않는다.
- 대역 제한에서 TCP는 버퍼(중계기 큐 + 서버 소켓)에 프레임이 쌓여 지연이 두 배가 된다.
- RDP-UDP2는 지연 기반 혼잡 제어(`RDPUDP2_QUEUE_DELAY_MS 30`, `rdpudp.c:183`) 덕에 지연을 억눌렀다. **대역이 좁은 망에서는 UDP가 낫고, 손실이 많은 망에서는 (FreeRDP 서버 기준) TCP가 낫다.** 둘 다 추정이 아니라 이 시험대의 측정이다. 단 TCP 큐 길이는 중계기 설정이 과장했을 수 있다.
- 테스트 서버는 대역폭을 보고 비트레이트를 낮추지 않는다(VBR 10 Mbit 고정). Windows는 autodetect 대역폭으로 품질을 낮춘다 [추정].

### 2.5 `/network:auto`가 바꾸는 것

[코드]:
- `ConnectionType=AUTODETECT` + `NetworkAutoDetect=TRUE`(`settings.c:1111`, `gcc.c:1050, 1109`)
- 경험 플래그 초기화. 그래서 앱이 뒤에 플래그를 다시 붙인다(`ConnectionArguments.swift:42–49`).

서버는 연결 시점과 세션 중에 RTT·대역폭 측정을 요청하고 FreeRDP가 응답한다. 결과는 통계 `rtt_ms`/`bandwidth_kbps`로 보인다(engine.md). 테스트 서버 값은 `rtt=2ms bw=65600kbps` [측정 probe.out]. Windows가 이 값으로 코덱 품질·프레임률을 정한다는 것은 Microsoft 문서의 일반 설명 수준이다 [추정]. 실기 HUD 값 기록이 필요하다.

### 2.6 저대역에서 AVC444 vs AVC420 — **설정이 먹지 않는다**

- [측정] 3 Mbit 행렬에서 클라이언트에 `/gfx:AVC444:off,AVC420:on,…`(앱의 `.avc420` 설정과 같은 문자열, `ConnectionArguments.swift:36`)을 줬다. 그런데 통계 API의 코덱은 **H.264 AVC444v2**였다(`bench/matrix-cap.json` `st_graphics`).
- 원인 [코드 `rdpgfx_main.c:493–498`]:
  - AVC420이 켜져 있으면 caps 10.x에 `AVC_DISABLED`를 붙이지 않는다.
  - caps 10.x에는 "AVC444만 끔" 플래그가 없다.
  - 서버는 caps ≥10이면 AVC444를 쓸 수 있다고 본다.
- Windows도 같은지는 미확인이다. Windows는 GPO "AVC444 우선"으로 정하고, caps 10.x 클라이언트에 AVC444를 보낸다 [추정].
- 고칠 것 (WP7): "AVC420" 설정일 때 `FreeRDP_GfxCapsFilter`로 10.x를 걸러 8.1(AVC420)만 광고하도록 한다. 8.1로 내려가면 잃는 것(10.x의 캐시·progressive 개선 등)을 확인해야 한다 [미확인].
- AVC420의 비트레이트 이득: 같은 화질에서 크로마 평면이 없으므로 일반적으로 AVC444(v2)보다 작다 [추정]. 실제 크기는 WP7 수정 뒤 같은 행렬로 재야 한다. 사용자는 "글자 색 경계가 약간 뭉개지는 것은 이해한다"고 했으므로 **저대역 프로필의 기본은 AVC420**이 맞는 방향이다.

### 2.7 접속 직후 4–5 s 느린 시작

[기존측정 HANDOFF §0g] 다중 모니터 접속 직후 4–5 s 동안 갱신이 적다. 전체 화면을 처음 보내는 구간이다. 원인 후보 [추정]:
- 서버가 첫 프레임들을 progressive/ClearCodec으로 화면 전체를 다시 보낸다.
- UDP Soft-Sync 이동(로컬 약 1 s, engine.md)
- autodetect 측정 구간

클라이언트가 줄일 수 있는 부분은 적다. 다만 이 구간에 디스플레이 모드 재접속이나 Suppress Output 같은 추가 왕복을 넣지 말 것(이미 `NARU_SUPPRESS_AFTER_DESKTOP_MS 1000`, `naru_session.c:492–493`). 측정은 실기에서 "접속 → 첫 전체 화면 완료" 시간을 HUD 통계로 기록하는 것부터 한다.

---

## 3. 가벼움 (Lightness)

### 3.1 A: 패치 0012 설계 — Progressive/RemoteFX 타일 작업

- 0004가 yuv.c에서 한 일 [코드 `patches/0004-client-decode-performance.patch` 1543–1660행]:
  - 타일마다 WinPR 풀 작업을 만들던 것을 `yuv_run_jobs`로 바꿨다.
  - 작은 영역(<256×256 px)이나 작업 1개는 호출 스레드에서 처리한다.
  - Apple에서는 `dispatch_apply_f(count, DISPATCH_APPLY_AUTO, …)`. 작업당 할당과 공유 `CountdownEvent` 잠금이 없다.
  - 그 밖의 플랫폼은 WinPR 풀을 유지한다.
  - 결과: AVC444 1080p 42.9 → 5.6 ms/프레임 [기존측정 HANDOFF §2].
- 같은 병이 있는 곳 [코드]:
  - `progressive.c:1845–1860`: 타일마다 `CreateThreadpoolWork` + `SubmitThreadpoolWork`. 1874 이후에서 대기·닫기.
  - `rfx.c:1080–1100`: 같은 구조. 1113 이후에서 대기.
  - [기존측정 research-rust.md §1.3] 작업자 표본 1577개 중 542개가 `CountdownEvent_Signal` 잠금이었고, 실제 타일 계산은 약 20개였다.
- 0012가 바꿀 것:
  1. 타일 매개변수 배열(`progressive->params`, rfx `params`)은 그대로 두고 제출 루프만 `progressive_run_tiles(params, count)`로 바꾼다. Apple은 `dispatch_apply_f`, 그 밖은 기존 경로.
  2. 작은 갱신(예: 타일 ≤4개)은 인라인으로 처리한다. 데스크톱형 작은 갱신이 대부분이기 때문이다.
  3. 타일 → surface 복사(`freerdp_image_copy_no_overlap`, 표본 36개)는 이미 각 작업 안에서 한다. 서로 다른 타일이 겹치지 않으므로 병렬로 안전하다. 확인 필요: progressive의 `updateRegion` 갱신이 작업 밖 단일 스레드인지.
  4. 오류 처리: 현재는 작업 하나가 실패하면 `status`가 바뀐다. dispatch 경로에서는 원자 변수로 첫 오류를 모은다.
- 측정 방법:
  - (1) `scripts/bench/decbench`에 progressive/rfx 입력을 넣어 비트 일치와 ms/프레임을 비교한다.
  - (2) `NARU_BENCH_CODECS=progressive,rfx python3 scripts/bench/bench.py --only codecs`를 패치 전후로 돌린다. 기대치는 bench.md의 Progressive 1080p 15.6 ms, RFX 32.4 ms 대비 절반 이하 [추정].
  - (3) `sample`로 `CountdownEvent` 표본이 0이 되는지 본다.
- 이번에 스레드를 끈 비교(정량 상한)는 **하지 못했다.** `UseThreads`를 끄는 길은 설정 `FreeRDP_ThreadingFlags`(앱 코드 필요) 아니면 시스템 설정 파일 `remotefx.json`(`rfx.c:271–306`, `freerdp_GetJSONConfigFile(TRUE, …)`, `helpers.c:255–310`, `KNOWN_PATH_SYSTEM_CONFIG_HOME`)뿐이다. 시스템 경로 쓰기에는 관리자 권한이 필요할 수 있어 시도하지 않았다. 다음 엔지니어는 naru-probe에 `--threading-off`(= `ThreadingFlags |= THREADING_FLAGS_DISABLE_THREADS`)를 넣으면 같은 측정을 1분 안에 할 수 있다.
- 실기 의미: Windows는 4096 px 초과 데스크톱에서 ClearCodec을 쓴다(스레드 풀 없음). Progressive는 H.264를 못 쓰는 경우의 대안이다. 이득은 "H.264를 못 받는 세션"에 국한된다 [추정].

### 3.2 복사 사슬 B·C·D — 무엇부터

복사 순서 [코드]:
1. 코덱 → GFX surface(`gdi/gfx.c`)
2. surface → gdi primary(`gfx.c:296`, `freerdp_image_scale`)
3. primary → 렌더러 back 슬롯(`MetalRenderer.upload`)
4. 다음 프레임에 다른 슬롯으로 따라잡기 복사(D, `MetalRenderer.swift:1067` `stale`)
5. 보간 기록

**D부터 하는 것이 위험이 가장 작다.**
- 렌더러 안에서 끝나고, 엔진·패치와 무관하며, 되돌리기 쉽다.
- 방법: 따라잡기를 CPU memcpy 대신 GPU blit(`MTLBlitCommandEncoder`, IOSurface 텍스처 간)으로 한다. 또는 front가 GPU에서 놓이는 즉시 back으로 바꾸는 "단일 쓰기 + GPU 복사" 방식.
- 지켜야 할 것:
  - (a) 더티 사각형: 슬롯마다 "마지막으로 최신이었던 세대 이후의 합집합"을 정확히 유지한다. `mirror_diff = 0` 시험(bench)과 interp `exact` 시험이 이를 잡는다.
  - (b) 이중 버퍼: GPU가 읽는 슬롯에는 쓰지 않는다(지금의 `inFlight` 검사 유지).
  - (c) 보간 기록: 보간기는 `ingest`에서 실제 프레임 내용을 본다. 복사가 GPU로 가면 ingest 시점이 GPU 완료 뒤여야 한다.
  - (d) 다중 모니터: `target.regions`마다 하위 사각형으로 자르는 지금 논리(`:1047–1062`)를 그대로 둔다.
- B(gdi primary 제거)와 C(H.264 커널 출력을 렌더러로 바로)는 엔진 구조(gdi가 primary를 전제로 함)를 바꿔야 하므로 그다음이다. B는 데스크톱 1장 분량(4K 33 MB, 7680×4742 146 MB)을 줄이므로 다중 모니터에서 효과가 가장 크다.

### 3.3 보간 메모리 E·F·G (interpolation.md 요약)

- 지금: 기록 ≥4장 + 출력 1–6장. 4K에서 +240 MB(x2)…+410 MB(x4), 1080p +70…120 MB [기존측정 §5]. VT 세션 캐시는 프로세스 전역에 +~120 MB 상주한다. 늘지는 않는다 [기존측정 §6 Leaks].
- 문서에 있는 선택지:
  - (E) 보간 출력을 "기본(마지막 실제 프레임) + R 크기 오버레이" 두 사각형으로 그린다. 출력 텍스처 대부분이 사라지고 4K GPU 작업 5–8 ms도 준다.
  - (E') 출력은 마지막 실제 프레임의 사본으로 두고 R만 합성한다(더티 갱신).
  - 정적 타일 마스크는 더티 사각형에서만 계산한다.
- (F) VT 세션 캐시 상한 축소·유휴 해제: 보간을 끄거나 창을 숨긴 지 N 분이 지나면 캐시를 버린다. 다시 켤 때 첫 쌍 59 ms 비용과 추정 시드 문제(HANDOFF §0f 버그)가 되살아나지 않게, 재생성 뒤 처음 3표본 제한 규칙을 유지한다.
- (G) 리사이즈 대기 중 슬롯 2장 추가 → 대기 데스크톱은 단일 버퍼.
- 순서: F(가장 작고 120 MB) → G → E.

### 3.4 유휴 비용

- 엔진만 [측정, `/usr/bin/time -l`, 20 s, `build/research-engine/out/idle-*.time`]:

| 서버 | 전송 | 엔진 CPU(user+sys / 20 s) | 코어 % | peak footprint |
|---|---|---|---|---|
| 1080p, 1 fps(거의 유휴) | UDP | 0.19 s | 0.95 % | 87 MB |
| 1080p, 1 fps | TCP | 0.17 s | 0.85 % | 85 MB |
| 720p, 30 fps 작은 갱신 | UDP | 1.23 s | 6.2 % | 45 MB |
| 720p, 30 fps 작은 갱신 | TCP | 1.33 s | 6.7 % | 43 MB |

  (디버그 Swift 프로브, 릴리스 FreeRDP. 1080p 쪽 footprint가 큰 것은 AVC444 버퍼와 1080p gdi/surface 2장 때문이다.)
- 숨긴 창·최소화 [코드]:
  - 서버 출력 억제: 창이 가려지거나 최소화되면 `setOutputSuppressed(true)`(`SessionWindowController.swift:1706–1717`). 서버가 그래픽 전송을 멈춘다(engine.md: 10 Mbit/s → 0).
  - 디스플레이 링크: 30틱 유휴나 비가시 상태에서 정지(`MetalDesktopView.swift:342–379`).
  - 계속 도는 앱 타이머: 클립보드 0.4 s(`:1553`), canResize 0.25 s(연결 직후에만), 그레이드 2 s(`:1592`), HUD 0.5 s(HUD 표시 중일 때), 적응형 Retina(`:1458`, 가려지면 early-return `:1467`). 엔진 쪽은 500 ms 통계 타이머와 UDP keepalive(4 s).
  - 숨긴 세션의 앱 전체 CPU는 재지 않았다(창이 필요해 이번 금지 조건에 걸림). WP11에서 `top -l 0 -pid`로 잴 것.
- 개선(WP11): 가려진 동안 클립보드 폴링은 `NSPasteboard.changeCount` 확인을 2 s로 늦추고, 그레이드·HUD 타이머는 멈춘다. 이득은 작다(추정 <0.5 % CPU). 그래도 "나루에 앉아 배터리로 쓰는" 시나리오에서는 타이머 깨움 횟수가 전력에 의미 있다 [추정].

### 3.5 시작·연결 시간

- 로컬: TCP+TLS+RDP 22–26 ms, 첫 프레임 H.264 260–400 ms, legacy 55–100 ms [기존측정 bench.md]. RTT 50 ms에서 연결 450 ms(≈9 RTT), 첫 프레임 870 ms(≈17 RTT).
- 실기: NLA+TLS 1.3 0.13 s [기존측정 HANDOFF §0].
- 이번 행렬: RTT 150 ms(TCP)에서 연결 1.40 s, 첫 프레임 2.10 s. UDP는 1.10 / 1.78 s [측정].
- 줄일 거리 [추정]: 연결 왕복 수는 프로토콜이 정한다. 남는 것은 §1.6의 3 s(FreeRDP 서버 한정)와 VT 세션 생성이다. 앱 실행부터 연결까지는 이번에 재지 않았다.

---

## 4. 로드맵 (다음 엔지니어용, 안정성 먼저)

### 4.1 작업 패키지 상세

**WP0 나쁜 망 시험대 상설화 (S)**
- 목표: 아래 모든 WP의 전후 비교를 한 명령으로.
- 단계:
  1. `build/research-engine/relay2.py`를 `scripts/bench/relay.py`의 상위 호환으로 편입한다. 키가 그대로라 기존 `bench.py`가 그대로 돈다.
  2. `stall-test.sh` 시나리오를 `bench.py`의 `exp_stall`로 옮긴다.
  3. `impair_matrix.py`의 손실·대역 행렬을 `exp_poor`로 옮긴다.
  4. 벤치 클라이언트를 현재 엔진으로 다시 빌드한다(`scripts/bench/build-client.sh`, 스냅샷 갱신). 지금 것은 0004 이전이다.
- 검증: §4.2 표가 다시 나오는지. 위험: 낮음. 승인: `scripts/`는 오케스트레이터 소유.

**WP1 생존 감시 (M) — 최우선**
- 목표: 반쯤 죽은 연결을 ≤10 s 안에 RECONNECTING으로 바꾼다.
- 단계:
  1. `naru_pre_connect`에서 `instance->heartbeat->ServerHeartbeat = naru_on_heartbeat`를 건다. period, count2, 마지막 수신 시각을 기록한다.
  2. 기존 500 ms 통계 타이머(`naru_stats.c`)에 감시를 더한다. `freerdp_get_stats(inBytes)`와 0003 터널 수신 바이트의 합이 `T = heartbeat ? period×count2 : 8 s` 동안 그대로면 "무음"이다.
  3. 무음이면 `freerdp_set_last_error_if_not(CONNECT_TRANSPORT_FAILED)`를 설정하고 전송 소켓을 shutdown한다(fd 접근 방법은 WP2와 공유). 그러면 `freerdp_check_event_handles`가 실패하고 기존 재연결 경로를 탄다.
  4. heartbeat 없는 서버에서는 8 s 무음일 때 먼저 1회 "찔러 보기" PDU(Refresh Rect 1px)를 보내고, 다시 4 s 무음이면 끊는다.
  5. 통계·HUD에 `liveness_ms`(마지막 수신 후 경과)를 추가한다.
- 손댈 곳: `Sources/NaruEngine/naru_session.c`, `naru_stats.c`, `naru_internal.h`, `include/NaruRDP.h`(필드 추가는 append-only 규칙).
- 검증:
  - 로컬: `stall-test.sh tcponly-stall-forever tcp-only 45 6 0 0` → reconnecting ≤ 16 s(6+10)
  - 오탐 시험: 1 fps 서버(35220 같은 것)로 10 min 유휴 → 재연결 0회
  - 실기: Windows heartbeat 주기 로그(WLog `HEARTBEAT_TAG` VRB)
- 위험: 오탐으로 쓸데없는 재연결. 그래서 Refresh Rect 찔러 보기가 필요하다.
- 승인: 불필요(코드 변경). 실기 관찰은 읽기 전용이라 기존 규칙 안이다.

**WP2 재연결 시도 마감 + 자체 재연결 루프 (M)**
- 목표: 시도 하나가 20 s를 넘지 않고, 포기 조건을 시간 기준으로 바꾼다.
- 단계:
  1. `client_auto_reconnect_ex` 대신 파사드 루프를 만든다. 오류 분기는 `client.c:1587–1623`을 그대로 옮긴다(errinfo, 자격증명 거부, 취소).
  2. 시도마다 감시 스레드(또는 `naru_reconnect_keepalive`가 불리는 스레드)가 20 s 마감 시 소켓을 shutdown한다. 이때 마감 표시를 따로 둬서 사용자 취소와 구별한다.
  3. 포기 조건은 "망이 있는 동안 10 min 실패". 망 없음은 WP3이 다룬다.
  4. 폭주 방지(`NARU_RECONNECT_*`)는 그대로 둔다.
- 검증: `KILL=1 stall-test.sh … 150 6 0 0` → 시도 번호가 약 20 s마다 증가. `stall-test.sh udp-blackhole-restore40 udp 75 6 40 1` → 복구 후 ≤ 2 s에 connected. engine.md의 TSan 해머를 다시 돌린다.
- 위험: 중. 자격증명 거부를 시도로 계속하면 계정 잠금이 생긴다. 기존 분기를 반드시 유지할 것.

**WP3 망·잠자기 인지 (M)**
- 목표: 깨어난 뒤나 망이 바뀐 뒤 ≤3 s 안에 재연결을 시작한다. 망이 없으면 무기한 "망 대기"(오버레이 문구 추가)로 둔다.
- 단계:
  1. 새 `Sources/NaruSession/NetworkWatcher.swift`: `NWPathMonitor` + `NSWorkspace` `didWake`/`willSleep` + 인터페이스 이름·주소 변화.
  2. `RDPSession`에 `naru_session_poke(reason)` C API를 추가한다. 무음 감시 임계값을 일시적으로 2 s로 낮추고, RECONNECTING 중이면 대기를 끊고 즉시 시도한다.
  3. DISCONNECTED(네트워크 사유)인 창은 경로가 `.satisfied`가 되면 자동으로 `reconnect()`한다. 사용자가 닫지 않은 한.
  4. 문자열은 `Strings.swift`에 둔다.
- 검증: 단위 테스트(가짜 경로 이벤트). 실기: 사용자가 Wi-Fi ↔ 테더링 전환, 뚜껑 닫았다 열기를 5회씩 한다.
- 위험: 중(UI 상태 기계). 승인: 실기 조작은 사용자가 직접.

**WP4 UDP 정지 → 빠른 TCP 강등 (M)**
- 목표: UDP만 죽었을 때 정지 ≤5 s, 같은 세션의 이후 재연결은 TCP.
- 단계:
  1. 감시 타이머에서 터널 READY + `UDP_GRAPHICS` 판정 + 터널 수신 바이트가 3 s(그림 흐르는 중)/8 s(유휴) 동안 정지한 반면 TCP는 살아 있으면 연결을 끊는다.
  2. 재연결 전에 `FreeRDP_SupportMultitransportUdp=FALSE`로 둔다. 재연결 사이 설정 변경이 유지되는지 확인 필요 [미확인].
  3. HUD에 "UDP 실패 → TCP"를 표시한다.
  4. 선택: 엔진 패치로 `RDPUDP_STALL_TIMEOUT_MS`를 클라이언트에서만 8 s로 줄인다. 사양(16 s)보다 짧으므로 Windows의 정상 유휴 터널을 끊을 위험이 있다. 1이 더 안전하다.
- 검증: bench `udp_death`(14.7 s → ≤5 s). `stall-test.sh udp-blackhole-restore40`.
- 기본값 결정(사용자 승인 필요): §2.3·§2.4로는 "손실 많은 망 = TCP 유리, 대역 좁은 망 = UDP 유리"다. 실기 Windows로 손실 경로를 재기 전에는 UDP 기본값을 유지하되 WP4로 손해를 막는 것을 권한다.

**WP5 3 s 멀티트랜스포트 정지 제거 (S)**
- 목표: UDP를 주지 않는 FreeRDP 계열 서버에서도 연결 ≤0.2 s.
- 단계: §1.6 (a). 다음 번호 엔진 패치에서 `multitransport_client_request`에 "서버가 Soft-Sync를 확인하지 않았으면 decline" 분기를 넣는다. 서버의 플래그가 어디에 남는지(`gcc.c`가 클라이언트 쪽 `MultitransportFlags`를 서버 값으로 덮는지) 먼저 확인한다.
- 검증: 오케스트레이터의 재현 명령(`test-gfx-server.sh PORT --codec avc420`, `--udp` 없음 + `/multitransport:udp`) → connected ≤0.2 s. `--udp` 서버에서는 여전히 UDP + TCP.
- 위험: 낮음. Soft-Sync 없는 Windows(2012 이전)에서 UDP를 못 쓰게 되는데, 그쪽은 대상이 아니다.

**WP6 프레임 ACK 흐름 제어 (M)**
- 목표: RTT 150 ms에서 60 fps(§2.2), 3 Mbit에서 지연 증가 없음.
- 단계:
  1. 실험 옵션 3종을 만든다: 조기 ACK(EndFrame 수신 즉시), 실제 `queueDepth` 보고, 조건부 `frame-ack:off`.
  2. 행렬로 비교한다(RTT 50/150 × 무제한/3 Mbit).
  3. 실기 Windows에서 같은 비교. Tailscale RTT가 낮으면 Network Link Conditioner 없이 할 방법이 없으므로, 사용자가 원격지에서 쓸 때 HUD로 재기.
- 손댈 곳: `channels/rdpgfx/client/rdpgfx_main.c:1596–1650`(엔진 패치), 또는 `naru_session.c`에서 `EndFrame` 래핑.
- 위험: 중. 서버가 망 용량 이상으로 보낼 수 있다.

**WP7 저대역 코덱 실효화 (S)**
- 단계:
  1. `.avc420` 설정에서 `/gfx-caps-filter`(또는 `FreeRDP_GfxCapsFilter`)로 10.x를 거른다. cmdline 이름은 `client/common/cmdline.c`에서 확인.
  2. 행렬 3 Mbit 케이스의 codec 열이 AVC420이 되는지 확인한다.
  3. 바이트·fps를 비교한다.
  4. "자동" 코덱에 대역폭 기반 전환(autodetect `bandwidth_kbps` < 5 Mbit면 다음 연결부터 AVC420)을 검토한다.
- 위험: 낮음. 8.1 caps의 부작용은 확인 필요.

**WP8 패치 0012 (S–M)** §3.1. 엔진 재빌드는 `scripts/build-freerdp.sh`(패치 글롭 수정 완료). 오케스트레이터가 `Frameworks/` 교체를 승인한다.

**WP9 복사 D (M)** §3.2. 검증: bench `mirror_diff`=0, `scripts/bench/render/interp-local.sh all`의 exact, 다중 모니터 `geom` 테스트.

**WP10 보간 메모리 F → G → E (M–L)** §3.3. 검증: interpolation.md §6의 footprint 10회 열고 닫기 시험과 같은 방식.

**WP11 숨김·유휴 비용 (S)** §3.4.

**WP12 소크 시험 (M)** §4.3.

### 4.2 "나쁜 망" 시험 행렬 (sudo 없이)

명령(서버·중계는 35210/35211, 벤치 클라이언트는 WP0 이후 현재 엔진으로):
```bash
cd /Users/gim-uhyeon/Documents/projectfolder/2025-2026/Naru-remote/build/research-engine
SET=loss python3 impair_matrix.py                       # ~3 min, 손실·RTT
SET=cap MOTION=full FPS=30 python3 impair_matrix.py     # ~2 min, 3 Mbit
python3 ack_test.py                                     # ~1.5 min, ACK 흐름 제어 (35230/35231)
# 끊김 시나리오 (서버 35200 필요: scripts/test-gfx-server.sh 35200 --size 1280x720 --fps 30 --motion small --codec avc420 --udp)
./stall-test.sh tcponly-stall-forever tcp-only 45 6 0 0
KILL=1 ./stall-test.sh tcponly-kill-then-stall tcp-only 150 6 0 0
./stall-test.sh udp-blackhole-restore40 udp 75 6 40 1
```

| 축 | 값 | 비고 |
|---|---|---|
| 전송 | TCP, UDP | |
| RTT | 0, 50, 150, 300 ms | 300은 아직 안 함 |
| 손실 | 0, 1, 5 % | TCP는 모형 |
| 대역 | 무제한, 10, 3, 1 Mbit | 10·1은 아직 안 함 |
| 갱신 | small(데스크톱), full(영상) | |
| 끊김 | 정지 5/20/∞ s, 절단, UDP만 차단, 경로 전체 차단 후 복구 | |

합격 기준(제안):
- 손실 1 %/RTT 150: 간격 p95 ≤ 2×(1/fps)+RTT, 250 ms 넘는 정지 0회/12 s
- 3 Mbit: 지연 p95 ≤ RTT+300 ms
- 끊김 시나리오: 정지 후 감지 ≤10 s, 경로 복구 후 그림 ≤3 s, DISCONNECTED 0회

### 4.3 소크 시험 정의 (사용자 기준: "렉 없음, 절대 안 튕김")

**로컬 소크(무인, 2 h)**:
- 구성: `naru-probe --seconds 7200`(또는 `--hammer-all`)을 relay2 경유로 30 fps 서버에 붙인다.
- 스케줄러 스크립트가 무작위 순서로 다음을 반복한다:
  - 5 min마다 `tcp_kill`
  - 7 min마다 `tcp_stall` 20 s
  - 11 min마다 `udp_drop` 10 s
  - 13 min마다 `rate_kbps` 1000으로 60 s
  - 17 min마다 경로 전체 차단 90 s
- 합격:
  - DISCONNECTED 0회
  - 각 장애 후 그림 복귀 ≤ (장애 길이 + 5 s)
  - "connected인데 fps 0"인 구간 ≤ 10 s
  - RSS 증가 < 5 %
  - 스레드 수 일정
  - 종료 후 `leaks` 0(기존 기준선 제외)
  - 유휴 구간 엔진 CPU < 1 %

**실기 소크(사용자 참여, 8 h)**:
- 실제 Windows 호스트, Tailscale, 앱(`dist/Naru.app`).
- 사용자가 하는 것:
  - 뚜껑 닫기/열기 10회(5 min–1 h 간격)
  - Wi-Fi ↔ 휴대폰 테더링 전환 5회
  - Wi-Fi 끄기 2 min 3회
  - 가능하면 셀룰러 이동 중 사용 30 min
- 기록: 앱 HUD 통계를 파일로 내보내는 옵션이 필요하다(없음 → WP1에서 `liveness_ms`와 함께 1 Hz CSV 로그 추가 권장).
- 합격:
  - "다시 연결" 버튼을 한 번도 누르지 않는다.
  - 깨어난 뒤 그림까지 ≤ 5 s(망이 있으면)
  - 망 전환 후 ≤ 5 s
  - 세션이 같은 Windows 세션으로 돌아온다(열어 둔 앱 유지)
  - 8 h 뒤 앱 footprint < 시작 + 50 MB
- 승인: 실기 입력은 사용자만. 호스트 쪽 설정 변경 없음.

---

## 5. 놀라운 것 / 모르는 것

**놀라운 것 (경보)**
1. 반쯤 죽은 TCP에서 무한 정지 [측정]. 오버레이도 없다.
2. 재연결 시도 하나가 무한 대기 [측정].
3. 앱의 "AVC420" 코덱 설정이 caps 10.x 서버에서 무력하다 [측정 + 코드 `rdpgfx_main.c:493–498`].
4. FreeRDP RDP-UDP2는 손실 5 %에서 37 % 프레임을 버리고 3.2 s를 멈췄다(TCP 모형은 0 s) [측정]. UDP 기본값의 근거는 실기에서 다시 확인해야 한다.
5. `TcpAckTimeout`의 `TCP_USER_TIMEOUT`은 macOS에서 무효다 [코드 + SDK grep]. FreeRDP 설정만 보고 "9 s면 끊긴다"고 믿으면 안 된다.

**모르는 것**
- Windows의 heartbeat 주기, GFX 미확인 프레임 한도, 손실 시 RDP-UDP 동작, 대역폭 적응 방식. 전부 실기 측정이 필요하다.
- 시도 1이 매달린 정확한 단계(TLS인지 NLA인지 활성화인지). 로그 수준을 올려 재실행할 것.
- 커널 수준 경로 소멸(ACK 없음)에서의 실제 감지 시간. keepalive로 ≈11 s 예상 [추정]이지만 sudo 없이는 재현할 수 없다. 실기 Wi-Fi 끄기로 확인한다.
- Progressive 스레드 끔 대 켬의 정량 상한(§3.1, 측정 못 함).
- 숨긴 창에서 앱 전체 CPU(창 띄우기 금지로 미측정).
- 재연결 사이 `SupportMultitransportUdp` 변경이 유지되는지(WP4).
- 8.1 caps(AVC420 강제)의 부작용(WP7).

## 부록: 이번에 만든 것

- `build/research-engine/relay2.py`: 확장 중계기
- `build/research-engine/stall-test.sh`: 끊김 시나리오(naru-probe)
- `build/research-engine/impair_matrix.py`: 손실·대역 행렬(bench 헬퍼 재사용, 출력 `build/research-engine/bench/`)
- `build/research-engine/ack_test.py`: ACK 흐름 제어 비교
- 결과: `build/research-engine/out/{stall/*,refused,idle-*,matrix-loss.txt,matrix-cap.txt}`, `build/research-engine/bench/{matrix-loss.json,matrix-cap.json,raw/}`
- 내가 띄운 서버(35200, 35210, 35220, 35230)와 중계기는 모두 종료했다.
