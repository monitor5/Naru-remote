# 코덱·엔진 개선 로드맵: HEVC / AV1 / 끊기지 않는 세션 (2026-12-17 19:10 KST)

범위: 조사, 로컬 측정, 다음 엔지니어용 작업 계획. `Sources/`, `patches/`, `scripts/`, `vendor/`, `Frameworks/`, `dist/`, `.build`는 건드리지 않았다. 실기 Windows에는 접속하지 않았고 `winhost.env`도 읽지 않았다. 내려받은 파일도 없다. 실험물은 모두 `build/research-codec/`에 있다.
`research-codecs.md`(어제 작성한 정성 평가)를 전제로 하며, 거기 있는 내용은 반복하지 않고 참조만 한다.

표기: **측정** = 여기서 직접 잰 값(명령·로그 명시), **코드** = 코드를 읽어 확인(file:line, `vendor/FreeRDP` = 3.34.2), **문서** = URL, **추정** = 위 근거에서 끌어낸 판단.

---

## 요약 (반 페이지)

1. **지금 "렉 먹고 끊기는" 쪽의 가장 큰 구멍은 코덱 선택이 아니라 코덱 실패 처리다.**
   - 서버가 보낸 그래픽을 클라이언트가 처리하지 못하면 FreeRDP는 대개 세션을 끊지 않는다. 대신 **GFX 채널을 조용히 닫는다.** 연결은 살아 있고 입력도 가는데 화면만 영영 멈춘다. 경로: `rdpgfx_recv_pdu` 오류 → `rdpgfx_on_data_received` 루프 중단 → drdynvc가 `dvcman_channel_close` 호출. 근거: 코드 `channels/rdpgfx/client/rdpgfx_main.c:2777-2782`, `channels/drdynvc/client/drdynvc_main.c:1985-1986, 2067-2068`.
   - H.264/HEVC 디코드 실패는 "ignoring update"로 넘어간다. 이 경우 다음 키 프레임이 올 때까지 해당 영역이 깨지거나 멈춘 채로 남는다(코드 `libfreerdp/gdi/gfx.c:895-898, 995-998, 1090-1093`).
   - Naru 쪽에는 이런 상태를 알아채는 장치가 하나도 없다. `naru_stats_channel_disconnected`는 caps 값만 0으로 되돌린다(코드 `Sources/NaruEngine/naru_stats.c:364-370`).
   - 반대로 서버가 그래픽 오류로 세션을 끊으면(`ERRINFO_GRAPHICS_SUBSYSTEM_FAILED`) FreeRDP는 같은 설정으로 자동 재연결한다(코드 `client/common/client.c:1588-1595`). 그래서 같은 코덱으로 다시 죽고, 4번 반복되면 "unstable"로 포기한다(코드 `naru_session.c:897-952`).
   - **결론: 첫 작업은 (a) 화면 정지 감지, (b) 다시 그리기 요청, (c) 문제 코덱을 끄고 조용히 재연결하는 폴백 사다리다.** 재연결 장치(`switchDisplayMode`, 깜빡임 방지 오버레이)는 이미 있다.
2. **HEVC(H.265), 클라이언트 쪽은 준비가 끝났고 측정으로 다시 확인했다.**
   - M1 Max의 VideoToolbox는 HEVC Main(8-bit 4:2:0), Main10, 4:4:4를 모두 하드웨어로 디코드한다. 최대 8192×4320까지 된다. 반면 **H.264 하드웨어 디코드는 4096×2304가 한계다.** 4112×2582부터는 하드웨어 세션 생성이 -12911로 실패하고 소프트웨어 디코드로 넘어간다(측정 `build/research-codec/vtprobe.log`, `vtprobe-sw.log`).
   - 즉 **4096을 넘는 화면에서 하드웨어로 쓸 수 있는 영상 코덱은 이 Mac에서는 HEVC뿐이다.**
   - 로컬 HEVC 테스트 서버로 종단 간 다시 돌렸다. 1080p, 4112×2582, 7680×4320 모두 capset 11.5에서 HEVC 4:2:0 하드웨어 디코드가 됐고, 클라이언트 디코드는 각각 2.0 / 5.8 / 11.1 ms/frame이었다. fps는 테스트 서버가 상한이다(측정 `e2e-hevc-*.log`).
3. **HEVC, 서버 쪽: Windows가 실제로 보내는지와 4096 벽을 넘는지는 여전히 실기 실험 1회로만 알 수 있다.** 레지스트리 2개를 바꾸고 재부팅해야 하므로 사용자 승인이 필요하다. 정확한 절차는 §2에 있다.
4. **AV1: 우리 vendor 트리(3.34.2)에 이미 클라이언트 디코드 코드가 있다.** `av1.c`, `av1_videotoolbox.c`(PR #14220)가 그것이다. 다만 `WITH_GFX_AV1`과 소프트웨어 디코더(dav1d 또는 libaom) 빌드가 필요하다.
   - 이 Mac(M1 Max)에는 AV1 하드웨어 디코드가 없다(측정 `VTIsHardwareDecodeSupported(av01)=false`). Apple 하드웨어 AV1은 M3/A17 Pro부터다.
   - AV1을 보내는 RDP 서버는 FreeRDP 서버(shadow)뿐이다. **Windows 호스트에서는 이득이 0이다.** 보류를 권고한다.
5. **업그레이드: 최신 릴리스는 3.34.2(2026-12-07), 즉 우리 버전이다.** master(3.35.0 예정)에 VideoToolbox HEVC 디코드는 아직 없다. 그러니 지금 업그레이드할 이유는 없다. 3.35.0이 나오면 0004 패치(h264.c/yuv.c)의 재작업이 가장 클 것이다(추정).
6. **코덱 정책 제안**: "자동(기본)", "부드러움 우선"(4:2:0, HEVC 우선, AVC444 끔), "선명한 글자 우선"(AVC444, HEVC 끔). 사용자 방침(약간 번져도 끊기지 않고 부드럽게)에 따라, 나쁜 망에서 쓸 프로필은 "부드러움 우선"을 권한다. 어느 모드든 폴백 사다리는 항상 켜 둔다.

## 작업 패키지 표 (우선순위 순)

| # | 목표 | 핵심 단계 | 주요 파일 | 검증 | 안정성 위험 | 규모 | 승인 |
|---|---|---|---|---|---|---|---|
| WP1 | **화면 정지 감지 + 오류 주입 벤치** | GFX 채널 닫힘 / 디코드 실패 연속 / 프레임 무소식 감지 → 상태 이벤트, 오류 주입 테스트 서버 | `naru_stats.c`, `naru_session.c`, `naru_internal.h`, 테스트벤치 패치(신규 `patches/testbench/0004-*`) | 로컬: 주입 시나리오 6종 → 감지 이벤트 1초 안 | 낮음(관측만) | M | 불필요 |
| WP2 | **폴백 사다리 (세션 유지 우선)** | ①다시 그리기 요청 ②조용한 재연결 ③문제 코덱 끄고 재연결(HEVC→AVC444→AVC420→Progressive), 호스트별 기억 | `naru_session.c`(재연결 전 설정 변경), `SessionWindowController.swift`, `RDPSession.swift`, `ConnectionArguments.swift` | WP1 벤치로 매 시나리오 "세션 유지 + 화면 복구", 실기: 정상 동작 회귀 | 중간(재연결 경로 변경) | M | 불필요 |
| WP3 | **엔진 패치 0012: rdpgfx 관용 처리** | 모르는 cmdId는 길이만큼 건너뜀, 허용 안 된 codecId는 그 명령만 버림, 디코드 실패 카운터 공개 | `patches/0012-rdpgfx-tolerant.patch` (rdpgfx_main.c, gfx.c, h264.c 접근자) | 업스트림 TestFreeRDPCodec*, WP1 벤치, ASan | 중간(프로토콜 경로) | S–M | 불필요 |
| WP4 | **코덱 정책 모드** | 프로필에 `codecPolicy` 추가: 자동 / 부드러움 우선 / 선명한 글자 우선, 인자 생성, HUD 표시 | `ConnectionProfile.swift`, `ConnectionArguments.swift`, 설정 UI, 단위 테스트 | 인자 단위 테스트, 로컬 HEVC 서버로 capset/flag 확인 | 낮음 | S | 불필요 |
| WP5 | **실기 HEVC 실험** | §2 절차: 읽기 전용 확인 → 레지스트리 2개 + 재부팅 → 1080p, 4112×2582, 다중 모니터 측정 → 원복 | 호스트(사용자), `Tools/winhost/probe.sh` | 표 §2.4 | 호스트 쪽 중간(재부팅, 비공식 값) | S | **필요**(설정 변경·재부팅) |
| WP6 | **HEVC 세션의 크기 정책** | `h264Session`(크기로 예측)을 "실제 확정 코덱 + 호스트별 학습 한계"로 교체, HEVC면 4096 벽 재연결 생략 | `SessionWindowController.swift`(`fitsCodec`, `modeSwitchNeeded`), `naru_stats.c`(확정 코덱 노출) | WP5 결과로 실기 재측정, 로컬 HEVC 서버 4112 | 중간 | M | WP5 결과 필요 |
| WP7 | **Windows HEVC 덤프 재생** | #13833 첨부 덤프를 받아 `/dump:replay`로 우리 디코더 확인(AUD, frameAttributes, 4:4:4 matrix 0) | `build/research-codec/` 하네스 | 프레임 수·오류 0·PSNR | 없음 | S | **필요**(외부 파일 다운로드) |
| WP8 | 망 쪽 끊김 줄이기(코덱 외) | UDP 막힘·중간 끊김 측정(릴레이), 세션 중 UDP→TCP 전환 검토, 자동 재연결 시간 단축 | `udp-stats.md` 계획, `naru_session.c` | 로컬 릴레이로 UDP 차단 | 중간 | M | 불필요 |
| WP9 | AV1 (보류) | `WITH_GFX_AV1` + dav1d 정적 빌드, AV1 테스트 서버(libaom) | `scripts/build-deps.sh`, `build-freerdp.sh` | 로컬 FreeRDP 서버 AV1 E2E | 낮음(기본 꺼짐) | L | **필요**(meson 설치·소스 다운로드) |
| WP10 | FreeRDP 3.35 추적 | 출시되면 패치 재적용, 0004 재작업, #14559/#14573 영향 확인 | `patches/*`, `build-freerdp.sh` | 기존 회귀 묶음 | 중간 | M | 불필요(소스 가져오기는 기존 절차) |

WP1–WP3이 "렉·끊김"을 가장 많이 줄인다. WP4는 사용자가 바로 체감할 수 있는 선택지다. WP5–WP6은 "고해상도에서도 부드럽게"를 위한 것이고 승인이 필요하다.

---

## 1. HEVC — 클라이언트(우리 엔진) 현황

### 1.1 광고하는 capset과 flag, 그리고 시점

- 앱 인자: 코덱 `.auto`일 때 `/gfx:AVC444:on,AVC420:on,HEVC:on,progressive:on,RFX:on`(코드 `Sources/NaruCore/ConnectionArguments.swift:34`). `HEVC:on`은 `GfxCodecHEVC`와 `GfxCodecHEVC444`를 둘 다 켠다(코드 `client/common/cmdline.c:2759-2763`). `HEVC:i420` / `HEVC:i444`도 받는다(같은 파일 2740-2756). `.avc420`과 `.progressive` 모드는 HEVC를 넣지 않는다(34-38행).
- 엔진 빌드: `WITH_GFX_AZURE=ON`이 기본(코드 `scripts/build-freerdp.sh:42, 100`). `WITH_GFX_AV1`은 지정하지 않았으므로 꺼져 있다.
- capset 전송: 채널이 열릴 때 한 번(`rdpgfx_send_supported_caps`) 보낸다. 10.7까지의 표준 capset 다음에, `freerdp_image_scaling_supported()`가 참이면 11.1/11.2/11.3/11.5를 덧붙인다(코드 `rdpgfx_main.c:606-654`). Naru는 `naru_register_image_scaler()`로 이 조건을 만족시킨다(`hevc.md`).
  - `HEVC_ENABLE 0x400`: 11.2 이상, `rdpgfx_hevc_enabled()`가 참일 때. 이 함수는 설정과 `freerdp_codec_supported(HEVC_I420)`, 즉 패치 0001의 64×64 IDR probe를 본다(코드 `rdpgfx_main.c:399-413, 627-628`).
  - `HEVC_I444 0x2000`: 11.5에서만, `GfxCodecHEVC444`와 4:4:4 probe가 둘 다 참일 때(코드 `rdpgfx_main.c:611-613, 631-632`).
  - `AVCMM_ENABLE 0x800`: `GfxCodecAVCMM`가 켜졌을 때만(코드 `rdpgfx_main.c:637-642`). cmdline은 `/gfx`에 `mixed`가 없으면 끈다(코드 `cmdline.c:2775`). 따라서 **지금 우리는 AVCMM을 광고하지 않는다.**
  - 실기 로그로 확인된 값: 11.2/11.3 = 0x402, 11.5 = 0x2402(측정, 어제 `Tools/winhost/logs/06-channels.log` 315-318행. `research-codecs.md` §1).
  - 측정(오늘): 로컬 HEVC 서버가 `caps=0xb0500`(11.5)을 확정했고 클라이언트 로그에 "HEVC confirmed by server"가 찍혔다(`build/research-codec/e2e-hevc-1080.log`).
- 확정 처리: 서버가 고른 capset에서 11.2 이상이고 0x400이 있으면 `allowedCodecs[HEVC420]`을, 11.5 이상이고 0x2000까지 있으면 `HEVC444`를 허용한다(코드 `rdpgfx_main.c:819-838`).

### 1.2 와이어 처리 (0x0010 HEVC420, 0x0012 HEVC444)

- `checkSurfaceCommand`가 `allowedCodecs`에 없는 codecId를 막는다. 막히면 `logSurfaceCommand`가 `CHANNEL_RC_NULL_DATA`를 돌려준다(코드 `rdpgfx_main.c:1854-1891, 1905-1906`). **그 결과 채널이 닫힌다**(§5.2).
- 페이로드 파싱(metablock, `cbNalSizes`, NAL 크기 표, 11.5의 `frameAttributes`)은 upstream 코드다(`research-codecs.md` §4, 코드 `rdpgfx_main.c` 605-660행 주변의 파서. 패치 0001은 파싱을 바꾸지 않는다).
- `gdi_SurfaceCommand_HEVC`(코드 `libfreerdp/gdi/gfx.c:925-1020`)
  - 표면마다 `freerdp_hevc_context_new(FALSE)`로 컨텍스트를 만든다.
  - codecId에 따라 PROFILE 0/1을 바꾸고 reset한다(962-980). 실패하면 `ERROR_NOT_SUPPORTED` 또는 `ERROR_INTERNAL_ERROR`를 돌려주고, 그러면 채널이 닫힌다.
  - `freerdp_hevc_decompress` < 0이면 "ignoring update"로 넘긴다(991-998).

### 1.3 디코더 경로

- 3.34.2 upstream의 HEVC 디코더는 FFmpeg과 Media Foundation뿐이다. 우리는 FFmpeg 없이 빌드하므로(`-DWITH_FFMPEG=OFF`, 코드 `build-freerdp.sh:90`) **VideoToolbox(패치 0001)가 유일한 HEVC 디코더다.** 다른 경로는 없다.
- 지원 형식(패치 0001 + 0011)
  - 8-bit 4:2:0(`f420`/`y420` 출력), 8-bit 4:4:4(`444f`/`444v`).
  - 10-bit(Main10)는 0011에서 10-bit 출력과 SDR 변환을 지원한다(`patches/README.md` 0011절).
  - Windows가 실제로 보내는 것은 Main 8-bit BT.709다(`research-codecs.md` §6).
- **크기 상한**
  - 코드상 상한은 `h264.c:1031`(폭 ≤ UINT16_MAX)과 `h264_videotoolbox.m:1059`(UINT16_MAX)뿐이다. 그 밖의 인위적 상한은 없다(코드).
  - 하드웨어 측정(`build/research-codec/vtprobe.swift`): VTCompressionSession으로 인코드한 뒤 `RequireHardwareAcceleratedVideoDecoder`를 켠 VTDecompressionSession으로 디코드했다. M1 Max, macOS 27.0.1, 12프레임, 합성 패턴.

| 코덱 | 1920×1080 | 3840×2160 | 4096×2304 | **4112×2582** | 5120×2880 | **7680×4320** | 8192×4320 |
|---|---|---|---|---|---|---|---|
| H.264 High (HW 필수) | 1.80 ms | 5.11 | 5.83 | **생성 실패 -12911** | 실패 | 실패 | 실패 |
| H.264 High (아무 디코더) | – | – | 5.07 (hw) | **15.06 ms (sw)** | – | **43.17 ms (sw)** | – |
| HEVC Main 8-bit 4:2:0 | 1.20 | 2.82 | 3.09 | **3.50 (hw)** | 4.63 | **9.57 (hw)** | 9.97 |
| HEVC Main10 | 1.21 | – | – | 3.50 | – | 9.41 | – |
| HEVC 4:4:4 (`HEVC_Main444_AutoLevel`) | 1.67 | – | – | 5.63 | – | 16.04 | – |
| AV1 | `VTIsHardwareDecodeSupported(av01)` = **false**, VT AV1 인코더 없음(-12908) |||||||

  - (측정, `vtprobe.log`, `vtprobe-sw.log`. 위 값은 동기 루프의 ms/frame이고 화면 내용은 합성 패턴이다. 실제 RDP 스트림의 디코드 시간은 §1.5 참고.)
  - 해석(추정, 강함)
    - Windows가 H.264를 4096×2304(36,864 MB) 이하에서만 쓰는 것과 **이 Mac의 H.264 하드웨어 상한이 정확히 겹친다.** H.264 Level 5.1/5.2 한계와 같은 값이다.
    - 설령 Windows가 4112 폭에 H.264를 보내더라도 여기서는 소프트웨어 디코드(4112×2582에서 15 ms 이상)가 됐을 것이다.
    - HEVC는 8K까지 하드웨어로 된다. **"4096 넘는 화면을 영상 코덱으로" 하려면 HEVC가 유일한 하드웨어 경로다.**
- **GPU 후처리(패치 0004)의 적용 범위**
  - HEVC도 `h26X_decompress`를 지나간다(코드 `libfreerdp/codec/hevc.c:142`).
  - 0004의 Metal 경로는 `h26X_decompress` 안에서 `h264->metal`이 있으면 `h264_metal_yuv420_to_rgb`를 탄다(코드 `patches/0004-client-decode-performance.patch` 61-73행).
  - 4:4:4 그림(`h264->yuv444`)이면 `metal_bind_decoded`가 FALSE를 돌려 CPU로 간다(같은 패치 1213행). `h264->metal`은 압축기가 아닌 모든 컨텍스트에서 만든다(같은 패치 293-297행).
  - → **HEVC 4:2:0은 GPU 경로, HEVC 4:4:4는 CPU 경로다**(코드. README의 "HEVC 4:4:4 stays on the CPU"와 일치).

### 1.4 4:4:4 대체 동작

- 패치 0001의 `hevc.c` 변경: 4:4:4 초기화가 실패하면 4:2:0 전용 컨텍스트를 만든다(`patches/README.md`).
- 이 Mac은 4:4:4 하드웨어 디코드가 된다(측정, 위 표).

### 1.5 로컬 종단 간 재측정 (헤드리스, 새 위치)

`hevc.md`의 절차를 새 디렉터리에서 다시 돌렸다.
- 서버 소스는 `build/research-codec/srv-src`다. `git archive 3.34.2`로 내보낸 뒤 `patches/0001`, `patches/testbench/0001`(`--exclude=libfreerdp/codec/h264_videotoolbox.m`), `patches/testbench/0002`를 적용했다. 모두 적용됐다.
- 빌드는 `build/research-codec/srv-build`(`WITH_GFX_AZURE=ON`, 나머지는 `test-gfx-server.sh`와 같음)이고 `srv-build.log` rc=0이다.
- 클라이언트는 `swift build -c release --product naru-probe --scratch-path .build-research-codec`로 만들었다(현 `Frameworks/` 엔진 = 0001·0003–0011).
- 실행: `freerdp-shadow-cli /port:3510x /bind-address:127.0.0.1 -auth /sec:tls /gfx-hevc:i420`(환경변수 `SHADOW_PATTERN_SIZE`, `SHADOW_PATTERN_MOTION`, FPS 60), 클라이언트 `naru-probe --trust --user x --password x --seconds 8 --size WxH -- /v:… /sec:tls "/gfx:AVC420:off,AVC444:off,HEVC:on"`. 끝나면 pid로 종료했다.

| 크기 | 확정 capset | 코덱 / 디코더 | 클라이언트 디코드 | 수신 fps | 로그 |
|---|---|---|---|---|---|
| 1920×1080 (full motion) | 0xb0500 | HEVC 4:2:0 / hw | 2.03–2.08 ms | 26–27 | `e2e-hevc-1080.log` |
| 4112×2582 (full motion) | 0xb0500 | HEVC 4:2:0 / hw | 5.79–5.91 ms | 10–11 | `e2e-hevc-4112.log` |
| 7680×4320 (bar) | 0xb0500 | HEVC 4:2:0 / hw | 11.06–11.08 ms | 6–8 | `e2e-hevc-8k.log` |

- fps 상한은 테스트 서버다. 소프트웨어로 패턴을 그리고 test-only 인코더를 쓰기 때문이다. `HANDOFF.md` §0f에도 같은 서버가 1080p에서 2코어를 다 써서 30 fps라고 적혀 있다(추정).
- 클라이언트 디코드 시간을 보면 4112×2582에서 60 fps(16.7 ms 예산)에 여유가 충분하다(측정 + 추정).
- HEVC 4:4:4를 와이어로 보내 본 적은 없다. 테스트 인코더가 4:2:0 전용이다.

---

## 2. HEVC — 서버(Windows 11 26300) 실험 계획 (모두 사용자 승인 필요, 아무것도 실행하지 않음)

근거: `research-codecs.md` §1, §5, 그리고 FreeRDP 이슈 #13833(문서 https://github.com/FreeRDP/FreeRDP/issues/13833 , 오늘 다시 읽음).

### 2.1 읽기 전용 확인 (호스트 변경 없음. 사용자 또는 오케스트레이터가 관리자 명령창에서 실행)

```
reg query "HKLM\System\CurrentControlSet\Control\Terminal Server" /v AllowReverseConnectGraphicsCaps
reg query "HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services"
reg query "HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations" /v DWMFRAMEINTERVAL
reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion" /v EditionID
reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion" /v CurrentBuild
powershell -NoProfile "Get-CimInstance Win32_VideoController | Select Name,DriverVersion,AdapterRAM"
wevtutil qe Microsoft-Windows-RemoteDesktopServices-RdpCoreTs/Operational /q:"*[System[(EventID=162 or EventID=170)]]" /c:10 /rd:true /f:text
```

- 두 번째 명령에서 볼 값: `HEVCModePreferred`, `bEnumerateHWBeforeSW`, `AVC444ModePreferred`, `AVCHardwareEncodePreferred`, `HEVCHardwareEncodePreferred`.
- Event 170의 "AVC hardware encoder enabled", Event 162의 프로필 이름은 AVD 문서에 나온다(문서 https://learn.microsoft.com/en-us/azure/virtual-desktop/graphics-enable-gpu-acceleration). 일반 Windows에서도 같은 ID를 쓰는지는 모른다(추정).
- 판정
  - GPU가 하드웨어 HEVC 인코더를 갖췄는지 본다. NVIDIA GTX 10xx 이상, AMD VCN, Intel Quick Sync(Skylake 이상)는 대체로 있다(추정).
  - 이벤트 170이 0이거나 GPU가 없으면 **실험을 중단한다.** #13833 보고로는 하드웨어 인코더가 없을 때 HEVC가 제안되지 않았다.

### 2.2 바꿀 값 (승인 후)

1. `reg add "HKLM\System\CurrentControlSet\Control\Terminal Server" /v AllowReverseConnectGraphicsCaps /t REG_DWORD /d 1 /f`
   - 문서화되지 않은 값이다. 26H2에서 "the server never picks an 11.x version"을 막는다(문서 #13833).
2. `reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services" /v HEVCModePreferred /t REG_DWORD /d 1 /f`
   - 문서화되지 않은 값이다. 26H2에서는 이 값이 있어야 HEVC420 프레임이 왔다고 한다(문서 #13833).
- (선택, 이미 켜져 있지 않으면) 같은 정책 키에 `bEnumerateHWBeforeSW=1`("Use hardware graphics adapters for all RDS sessions"). 이미 AVC444v2가 나오므로 `AVC444ModePreferred` 계열은 아마 켜져 있다(추정).
- **재부팅 / 재로그인 필요 여부: 모른다.** #13833에는 적혀 있지 않다(문서). AVD 문서는 HEVC 정책 적용 후 재부팅을 요구한다(문서, 위 URL).
  - 권장 순서: (a) 값 설정 → 새 RDP 연결로 확인. (b) 안 되면 `TermService` 재시작. 단, 사용자 세션이 끊기므로 사용자 승인이 필요하다. (c) 그래도 안 되면 재부팅.
- **원복**: `reg delete … /v AllowReverseConnectGraphicsCaps /f`, `reg delete … /v HEVCModePreferred /f`(추가로 넣은 값도 삭제) → 같은 수준(새 연결 / 서비스 재시작 / 재부팅)으로 적용. 실험 전에 2.1 출력을 저장해 두고 원복 후 같은 명령으로 비교한다.

### 2.3 위험 (추정)

- 비공식 값이라 Windows 업데이트로 동작이 바뀔 수 있다.
- 11.x를 고른 서버가 지금 측정된 동작(H.264 크기 한계, 라이브 리사이즈 시 `ERRINFO_GRAPHICS_SUBSYSTEM_FAILED`)을 바꿀 수 있다.
- #13833에서 Server 2022/23H2는 HEVC를 고르자 첫 프레임에서 세션을 끊었다. 26300에서는 정상이었다는 보고(같은 이슈, PR #14526)가 있지만, **WP1–WP2(폴백 사다리)를 먼저 넣고 실험하는 편이 안전하다.**
- 사용자 Windows Terminal, 채팅 앱 등의 창 배치가 해상도 변경으로 다시 정렬된다(`Tools/winhost/README.md`).

### 2.4 측정 순서와 기록할 것

모든 측정은 `Tools/winhost/probe.sh`(LOCK, 입력 없음)로 한다. 움직이는 내용은 오케스트레이터가 README의 자기 종료 콘솔로 띄운다.

| 순서 | 접속 | 기록 | 통과 기준 |
|---|---|---|---|
| 0 | 값 바꾸기 전 기준선 1920×1080, `.auto` 인자 + UDP | 확정 capset(0xa0701 예상), 코덱, fps, `kbps in`, dec ms | 어제 값 재현 |
| 1 | 값 바꾼 뒤 1920×1080, 같은 인자 | **확정 capset이 0xb0200/0xb0300/0xb0500 중 하나인지**, flags에 0x400이 있는지("HEVC confirmed by server" 로그), HUD `codec=HEVC 4:2:0` | 11.x + HEVC |
| 2 | 1920×1080 콘솔 스크롤 30초: HEVC vs AVC444v2(`HEVC:off`로 비교) | fps, `kbps in`(UDP 포함), dec ms, 글자 화질 PNG 1장씩 | 비트레이트 비교(문서상 25–50% 절감) |
| 3 | **4112×2582 접속** | 코덱이 HEVC인지 ClearCodec인지 | **핵심 질문**: HEVC면 4096 벽이 풀린 것 |
| 4 | 4112×2582에서 콘솔 스크롤 | fps, kbps, dec ms(로컬 예측 ≈ 6 ms) | ClearCodec 64 fps / 2–3 Mbit/s(README)와 비교 |
| 5 | 라이브 리사이즈 1920×1080 → 4112×2582 (HEVC 세션) | 세션 유지 여부, 오류 정보 | `ERRINFO_GRAPHICS_SUBSYSTEM_FAILED`가 사라지는지 |
| 6 | 다중 모니터 2대·3대(`Tools/winhost/onscreen-multimon.sh`, **별도 사용자 승인**) | 모니터별 코덱(HUD), updates/s | 원 해상도(4112×4742 / 7680×4742)에서 HEVC 유지 여부 |
| 7 | 원복 후 0번 재측정 | 기준선과 같은지 | 원복 확인 |

실패해도 의미가 있다. 1번에서 10.7이 그대로면 원인은 GPU/에디션 쪽으로 좁혀진다(`research-codecs.md` §5 표).

### 2.5 실험 결과 (2026-12-17 19:44~19:52 KST, 오케스트레이터가 사용자 승인 후 실행)

- 읽기 전용 확인: 두 값 모두 없었음. Windows 11 Pro 26300.10251, AMD Radeon 780M, 이벤트 170 = `AMDh264Encoder` 사용 가능, 계정은 관리자(UAC 동의 창, 암호 없음).
- 값 2개 설정 후 **재부팅·서비스 재시작 없이 다음 새 연결에서 바로** capset `0xb0200`(11.2) + `HEVC 4:2:0` 하드웨어 디코드.
- **4112×2582 접속: HEVC 4:2:0 유지(63.7~64.0 fps, 디코드 5.8~6.6 ms, 42 s 내내).** 이전에는 같은 크기에서 ClearCodec 이었다 → 이 호스트에서 4096 벽은 HEVC 로 풀린다.
- 세션 중 1920×1080 → 4112×2582 라이브 리사이즈: 86 ms 만에 전환, 세션 유지(H.264 세션에서는 `ERRINFO_GRAPHICS_SUBSYSTEM_FAILED` 였다).
- 1080p 비교(같은 스크롤 콘솔): HEVC 75.0 fps·1.24 Mbit/s, AVC444v2(`HEVC:off`) 72.8 fps·0.86 Mbit/s. 이 내용물에서는 HEVC 가 비트를 약 40 % 더 썼다(Microsoft 의 "25~50 % 절감"은 재현되지 않음). `HEVC:off` 면 서버가 AVC444v2 를 보내므로 클라이언트가 연결마다 고를 수 있다.
- 표 전체와 원복 명령: `Tools/winhost/README.md` 마지막 절. 값은 **설정된 채로 있다**(사용자가 유지하기로 결정: "그대로 둔다").
- 못 잰 것: 다중 모니터(별도 승인), 색 글자 선명도, 손실·저대역에서의 HEVC 대 AVC444v2, 이 값이 다른 RDP 클라이언트에 주는 영향.
- 이 결과로 바뀌는 계획: WP5 완료. **WP6(크기 정책)이 바로 다음** — 자동 모드는 "모니터가 4096×2304 이내면 `HEVC:off`(AVC444v2, 선명), 넘으면 HEVC" 가 측정상 합리적이고, 호스트가 HEVC 를 보내는지는 확정 capset(11.x)과 코덱으로 연결 뒤에 알 수 있으므로 호스트별로 기억한다. 현재 앱은 크기만 보고 `h264Session` 을 예측하므로 HEVC 호스트에서도 4096 을 넘을 때 불필요한 재연결을 한다.

---

## 3. AV1

### 3.1 vendor 트리(3.34.2)에 있는 것 (코드)

- 상수: `RDPGFX_CAPVERSION_FRDP_1 0x00010000`, `FRDP_2 0x00020000`(AV2), `RDPGFX_CODECID_AV1 0x0001`, flag `AV1_I444_SUPPORTED 0x10000000` / `AV1_I444_DISABLED 0x20000000`. 모두 `#if defined(WITH_GFX_AV1)` 안에 있다(코드 `include/freerdp/channels/rdpgfx.h:110-114, 165-170, 201-203`).
- 클라이언트 광고와 확정: `rdpgfx_main.c:656-720`(AV1/AV2 capset), `811-816`(확정). 디코드는 `gfx.c:495-570`(`gdi_SurfaceCommand_AV1`)이다. AV1 실패도 "ignoring"으로 처리된다(547-550).
- 디코더: `libfreerdp/codec/av1.c`(1187행, libaom 또는 dav1d), `av1_videotoolbox.c`(700행, PR #14220). 이미 3.34.2에 들어 있다(오늘 확인. `research-codecs.md` §4의 "upstream에 있다"가 우리 트리를 뜻함).
- 빌드 옵션(코드 `cmake/ConfigOptions.cmake:140-142`, `libfreerdp/codec/CMakeLists.txt:54-57, 153-198`)
  - `WITH_GFX_AV1`(기본 OFF, experimental), 디코더 `WITH_DAV1D` 또는 `WITH_AOM`.
  - `WITH_AV1_VIDEOTOOLBOX`는 **소프트웨어 디코더가 있을 때만** 켤 수 있다. `cmake_dependent_option` 조건에 `_av1_software_decoder`가 들어 있다(185행). 즉 VideoToolbox 단독 AV1 빌드는 불가능하다.
- VideoToolbox AV1 경로: 8-bit 4:2:0과 4:4:4(biplanar)만 지원한다. high bit depth와 단색은 소프트웨어로 보낸다(코드 `av1_videotoolbox.c:329-331, 365-367`). 첫 프레임에서 실패하면 소프트웨어로 넘어가고(651-653), `VTIsHardwareDecodeSupported`로 판정한다(678).
- 우리 빌드: `WITH_GFX_AV1`을 지정하지 않았다(코드 `build-freerdp.sh:82-105`). → **현재 엔진에는 AV1 코드가 들어 있지 않다.**

### 3.2 upstream

- #14220 "decode with Apple VideoToolbox"는 2026-11-18 merge, 3.34.0 포함(문서 https://github.com/FreeRDP/FreeRDP/releases , https://github.com/FreeRDP/FreeRDP/pulls?q=is%3Apr+videotoolbox).
- 3.34.0에는 이 밖에 AV2(#13925), "offer only the selected AV codecs"(#14188), AV2 스레드 디코드(#14222) 등이 있었다.
- 3.34.2 이후 master에 AV1 관련 변경은 찾지 못했다(문서, 같은 PR 목록. 제목 기준이라 본문까지 확인한 것은 아님).

### 3.3 누가 AV1을 RDP로 보내나

- **FreeRDP 서버(shadow)만**: libaom 인코더(`WITH_AOM`). ChangeLog 3.25.0에 "currently works only with FreeRDP based servers"(`research-codecs.md` §2).
- Windows / AVD: 없음(MS 문서에는 H.264와 HEVC만 나옴, `research-codecs.md` §3).
- xrdp, gnome-remote-desktop: AV1 RDP 지원 흔적을 찾지 못했다(검색. g-r-d 쪽은 GNOME Shell 화면 녹화용 AV1 초안 MR뿐, 문서 https://gitlab.gnome.org/GNOME/gnome-shell/-/merge_requests/2760). 부재를 확인한 것일 뿐 증명은 아니다.
- FreeRDP proxy: 별도로 확인하지 않았다(미확인).

### 3.4 Naru에 AV1을 넣으려면

- 하드웨어: 이 Mac(M1 Max)은 없다(측정 `VTIsHardwareDecodeSupported(av01)=false`, `vtprobe.log`). Apple 하드웨어 AV1 디코드는 M3 / A17 Pro부터다(코드 주석 `av1_videotoolbox.c:20`, `CMakeLists.txt:177`. Apple의 M3 발표도 AV1 디코드를 언급했다고 알고 있으나 원문 URL은 이번에 확인하지 않았다 — 추정).
- 소프트웨어: **dav1d**
  - 라이선스는 BSD-2-Clause다(VideoLAN 프로젝트. 추정, 원문 미확인). LGPL 문제는 없다.
  - 성능 공개 수치로는 dav1d 0.1.0 시절 Apple A12X에서 1440p60, 4K30이 보고됐다(문서 https://medium.com/@ewoutterhoeven/dav1d-0-1-0-release-the-first-benchmarks-5404360e44e3). M1 Max(P코어 8개)에서 현재 버전이면 1080p 화면 공유 스트림은 넉넉하게 실시간이고, 4K는 수 ms에서 10 ms대일 것이다(추정, 측정 아님).
  - 바이너리 크기: 정적 arm64 라이브러리로 1–2 MB 수준(추정).
  - 빌드에는 **meson이 필요하다**(ninja는 있음, `which meson` → 없음. 측정). arm64는 nasm이 필요 없다. → meson 설치(Homebrew/pip)와 소스 다운로드가 필요하므로 **승인 대상**이다.
- 로컬 AV1 테스트 서버: shadow를 `WITH_GFX_AV1=ON -DWITH_AOM=ON`으로 빌드해야 한다. libaom 소스(cmake 빌드, arm64)를 받아야 하므로 역시 다운로드 승인이 필요하다. 클라이언트는 `/gfx:…,AV1:on` 계열 옵션(정확한 철자는 `cmdline.c`의 AV1 분기에서 확인할 것)이다.
- 엔진 변경: `build-freerdp.sh`에 `-DWITH_GFX_AV1=ON -DWITH_DAV1D=ON`, `build-deps.sh`에 dav1d를 추가한다. 앱 인자에는 AV1 기본 꺼짐.

### 3.5 가치 판단

- **Windows 호스트 대상으로는 이득이 0이다.** Windows는 FRDP_1 capset을 모르고 무시한다.
- 의미가 생기는 경우
  - (a) 사용자가 Linux/Mac 쪽에 FreeRDP shadow 서버를 직접 띄워 원격 작업할 때. AV1이 H.264보다 비트레이트가 낮아 느린 망에 유리하다.
  - (b) 장래에 M3 이상 Mac을 쓸 때.
- 비용: 의존성 1개(dav1d) 추가, 빌드 도구 설치, 실험적 ABI. → **보류(WP9).** 사용자가 "FreeRDP 서버를 직접 쓸 계획"이라고 하기 전까지는 하지 않는 것을 권한다.

---

## 4. 업그레이드 경로

- **최신 릴리스: 3.34.2 (2026-12-07)**(문서 https://github.com/FreeRDP/FreeRDP/tags ; 그 위 태그 없음). 즉 우리 vendor와 같다. 3.34.2의 GFX 관련 수정은 "GFX frame IDs that froze the picture after 8 frames"(#14375), zgfx 버퍼(#14435), 영구 캐시 슬롯(#14471) 등으로 이미 포함돼 있다(문서 releases).
- master(마일스톤 3.35.0, 미출시)에 들어간 관련 PR(문서, PR 페이지)
  - **#14526** (12-09): 이미지 스케일러 없이도 11.x capset을 광고한다. → Naru는 `naru_register_image_scaler()`로 이미 해결했으므로 필요 없다. 3.35로 가면 그 우회가 불필요해질 뿐이다.
  - **#14559** (12-15): NV12를 직접 디코드한다. FFmpeg/MF/MediaCodec/WebCodecs용이고 "VideoToolbox and OpenH264 keep I420". 그러나 `h264.c`와 `yuv.c`를 고치므로 **0004와 충돌할 가능성이 높다**(추정).
  - **#14573** (12-11): VideoToolbox **인코더** 쪽(MaxFrameDelayCount 0, SPS no reorder). 클라이언트 디코드와는 무관하다. 다만 테스트 서버 패치(testbench/0001의 VT 저지연 스위치)와 겹친다(추정).
  - #14511 (12-09): AVC444v2 인코드 폭 정렬(서버 쪽).
  - **VideoToolbox HEVC 디코드 PR은 없다**(12-15 기준 VideoToolbox PR 목록). → 0001은 계속 우리 패치다.
- 우리 패치별 판단(추정, 패치 내용과 PR 설명 기준)

| 패치 | 3.35에서 |
|---|---|
| 0001 VT HEVC | 계속 필요. #14559가 `h264.c` 주변을 건드리면 hunk 재작업 소폭 |
| 0003 통계 접근자 | #14076("count what the decoders report in the client stats", 12-07 merge)과 겹칠 수 있음. 내용 비교 필요 |
| 0004 디코드 성능 / Metal | **가장 큰 재작업**(`h264.c`, `yuv.c` — #14559) |
| 0005 드라이브/오디오/프린터 | 영향 적음 |
| 0006 urbdrc | 영향 적음 |
| 0007 disp 모니터 수 | upstream 반영 여부 미확인 |
| 0008 AudioToolbox AAC | 영향 적음 |
| 0009 오디오 형식 이벤트 | 영향 적음 |
| 0010 cliprdr 파일 | #14571 등 채널 잠금 변경과 겹칠 가능성 |
| 0011 VT 색 메타데이터 | 0001과 같이 움직임 |

- **결론**: HEVC444와 AV1을 위해 업그레이드할 필요는 없다. 둘 다 3.34.2에 이미 있다(HEVC444는 와이어와 디코드, AV1은 빌드 옵션). 백포트할 PR도 지금은 없다. 3.35.0이 나오면 안정성 수정 목록만 보고 판단한다(WP10). 그 전에는 **3.34.2 고정 + 우리 패치**가 가장 싸고 안전하다.

---

## 5. 안정성 우선 코덱 정책

### 5.1 모드 제안 (WP4)

| 모드 | 인자(`/gfx:`) | 광고 결과 | 의도 |
|---|---|---|---|
| 자동(기본, 현재 `.auto`와 같음) | `AVC444:on,AVC420:on,HEVC:on,progressive:on,RFX:on` | 10.7 + 11.x, 0x402/0x2402 | 서버가 고름. Windows는 지금 AVC444v2 |
| **부드러움 우선**(권장: 나쁜 망, 큰 화면) | `AVC444:off,AVC420:on,HEVC:i420,progressive:on,RFX:on` | AVC444 끔, HEVC 4:2:0만(11.5에도 0x2000 없음) | 4:2:0 → 비트레이트·디코드 부담 최소. HEVC가 오면 하드웨어, 큰 화면에서도 영상 코덱 가능성 |
| 선명한 글자 우선 | `AVC444:on,AVC420:on,HEVC:off,progressive:on,RFX:on` | 11.x는 나가지만 HEVC flag 없음 | 서버가 11.x를 골라도 AVC444v2 유지(HEVC는 4:2:0으로 떨어지므로) |

- "부드러움 우선"에서는 `/network:auto` 유지와 `fontSmoothing` 끄기를 함께 권할 만하다(ClearType 색 가장자리는 4:2:0에서 번짐). 이는 사용자 선택에 맡긴다(추정).
- 기존 `.avc420`, `.progressive`, `.legacy`는 "고급"으로 남긴다.
- 어느 모드든 **폴백 사다리(5.3)는 항상 켜 둔다.**

### 5.2 지금 디코더 실패나 해석 못 하는 데이터가 오면 (코드 추적)

| 사건 | 경로 | 결과 |
|---|---|---|
| H.264/HEVC/AVC444/AV1 비트스트림 디코드 실패(rc<0) | `gfx.c:895-898` / `995-998` / `1090-1093` / `547-550`: WARN 후 `CHANNEL_RC_OK` | **세션·채널 유지.** 해당 사각형은 갱신 안 됨. P 프레임 기반이라 다음 키 프레임(IRAP)까지 실패가 이어짐(`hevc.md`: "following P (rc -1, waits for IRAP)") → **부분 정지 또는 잔상**. 서버는 계속 프레임 ack를 받으므로 키 프레임을 따로 보낼 이유가 없음(추정) |
| ClearCodec / Planar / Progressive 디코드 실패, 표면 밖 좌표(`is_within_surface`), 디코더 컨텍스트 생성·reset 실패(HEVC 프로필 전환 실패 포함) | `gfx.c:751-754, 811, 1384-1387, 64-71, 949-980` → `ERROR_*` | ↓ 다음 줄과 같음 |
| 허용 안 된 codecId(확정되지 않은 HEVC/AV1 등), 모르는 codecId | `rdpgfx_main.c:1875-1890` → `CHANNEL_RC_NULL_DATA` (1905-1906) | ↓ |
| 모르는 RDPGFX cmdId(Windows 신버전의 새 PDU) | `rdpgfx_main.c` switch `default: CHANNEL_RC_BAD_PROC` (2714-2716) | ↓ |
| ↑ 위 세 경우의 공통 결과 | `rdpgfx_recv_pdu` 오류 → `rdpgfx_on_data_received` 루프 중단(2777-2782, 남은 PDU도 버림) → drdynvc `dvcman_receive_channel_data` 실패 → **`dvcman_channel_close`**(`drdynvc_main.c:1985-1986`, `2067-2068`) → 서버에 Close 전송, `OnClose`/`OnChannelDisconnected` | **GFX 채널이 닫히고 TCP 세션은 유지.** close가 성공하면 상태 코드가 OK로 바뀌어 `setChannelError`도 불리지 않는다 → `freerdp_check_event_handles`가 실패하지 않으므로 **Naru는 재연결하지 않는다.** 화면은 마지막 프레임으로 멈추고 입력은 계속 간다. Naru의 반응은 `naru_stats_channel_disconnected`가 caps를 0으로 바꾸는 것뿐(`naru_stats.c:364-370`). Windows가 GFX 채널이 닫힌 세션을 어떻게 다루는지(다시 열기, 레거시 비트맵으로 전환, 세션 종료)는 **모름**(추정: 갱신 없음 = 정지) |
| 서버가 그래픽 오류로 세션 종료(`ERRINFO_GRAPHICS_SUBSYSTEM_FAILED 0x112F`, 예: H.264 세션을 4096 밖으로 라이브 리사이즈) | `client.c:1588-1595`는 이를 네트워크 끊김처럼 보고 자동 재연결 → `naru_thread_main`의 재연결 루프(`naru_session.c:940-993`) | **같은 설정으로 재연결.** 원인이 코덱이면 다시 죽고, 10초 안의 재연결이 4번 이어지면 `unstable`로 포기(`naru_session.c:897-952`) → 사용자에게는 "연결이 계속 끊김"으로 보임 |
| 패킷 자체가 깨짐(헤더 길이 불일치 등) | `rdpgfx_main.c` 파서 `ERROR_INVALID_DATA` | 채널 닫힘(위와 같음) |

- 측정하지 못했다: 이 정지 시나리오를 실제로 일으켜 보지 않았다. 엔진 수정 없이는 오류를 주입할 방법이 없다. WP1의 오류 주입 서버가 그 수단이다.
- 관찰된 사례(문서 #13833): 다른 클라이언트에서 "unhandled caps reset (0x001B) and diagnostic (0x0014) PDUs closed the channel". 3.34.2에서는 둘 다 처리된다(코드 `rdpgfx_main.c:2700-2712`). 같은 종류의 미래 PDU는 `default`로 떨어져 채널이 닫힌다.

### 5.3 세션을 절대 떨어뜨리지 않는 폴백 사다리 (WP1–WP3 설계)

감지(프로토콜 스레드, `naru_stats.c`의 래퍼를 확장)
- D1 GFX 채널 닫힘: `naru_stats_channel_disconnected`에서 RDPGFX이고 세션이 connected·비-사용자 종료면 "gfx_lost" 이벤트를 낸다.
- D2 디코드 실패 연속: 지금은 gdi가 rc<0을 OK로 바꾸므로 래퍼가 볼 수 없다. 두 가지 방법이 있다.
  - (a) 패치 0012에서 `H264_CONTEXT`에 실패 카운터와 접근자(`h264_context_get_option(…_DECODE_ERRORS)`)를 추가한다.
  - (b) 래퍼에서 surface의 h264/hevc 컨텍스트 상태를 비교한다.
  - (a)가 깔끔하다.
- D3 무소식: 연결 상태인데 GFX EndFrame이 N초(예: 8초) 동안 없고, 사용자 입력은 있었으며, 직전까지 프레임이 오던 경우. 서버 쪽 정지와 망 정체를 포함한다. 정상 유휴(Windows 유휴 4–10 fps, README)와 구분하려면 "입력 후 2초 안에 갱신 0"을 쓴다(추정, 튜닝 필요).

복구(낮은 단계부터, 각 단계는 실패 시에만 다음으로)
1. **다시 그리기 요청**: Suppress Output(allow=0) → (allow=1), 또는 Refresh Rect PDU(전체 화면). Naru에는 Suppress Output 큐가 이미 있다(`naru_session.c:390-570`). 서버가 GFX에서 Refresh Rect에 키 프레임으로 응답하는지는 **모른다**(추정). 실기에서 확인한다. D2(디코드 실패)에 대한 1차 대응이다.
2. **조용한 재연결, 같은 설정**: `switchDisplayMode`와 같은 방식(마지막 프레임 유지, 오버레이 없음, 작은 알림)(코드 `SessionWindowController.swift:1821-1833`). D1(채널 닫힘)과 D3에 대응한다.
3. **문제 코덱을 끄고 조용한 재연결**: 이 세션 동안(그리고 호스트 프로필에 "최근 실패 코덱"으로 24시간) 한 단계 낮춘다. HEVC → (HEVC 끔) AVC444 → AVC420 → Progressive/RFX만 → `-gfx`(레거시). 판단 근거는 확정 capset과 마지막 codecId(stats에 이미 있음)다.
   - 엔진 자동 재연결(`client_auto_reconnect_ex`) 경로에서는 재연결 전에 `freerdp_settings_set_bool(FreeRDP_GfxCodecHEVC, FALSE)` 등을 설정하면 된다(코드 `naru_session.c:979` 직전에 삽입 가능, 추정. FreeRDP는 재연결 때 settings를 재사용하고 capset은 채널이 다시 열릴 때 새로 보낸다).
   - `ERRINFO_GRAPHICS_SUBSYSTEM_FAILED`가 연결 후 짧은 시간 안에 두 번 나면 이 단계로 바로 간다. storm guard가 "unstable"로 포기하기 전에 코덱을 낮추는 것이 핵심이다.
4. 크기 축소: `largeDesktopPolicy` 임시 전환(H.264 한계 안으로).
5. 그래도 안 되면 지금처럼 오버레이에 재연결 버튼.

- 사다리 상태는 HUD에 한 줄로 표시한다(예: "코덱 낮춤: HEVC 실패 → AVC444"). 성공적으로 10분 유지되면 다음 연결에서 원래 정책을 다시 시도한다.
- 관용 처리(WP3, 패치 0012)는 사다리 앞단에서 채널이 닫히는 일 자체를 줄인다.
  - 모르는 cmdId는 `packetlen`만큼 건너뛴다. 헤더 길이를 이미 검증했으므로 안전하다(추정).
  - 허용 안 된 codecId는 그 명령만 버리고 D2 카운터를 올린다.
  - `is_within_surface` 실패는 그 명령만 버린다.
  - 이 변경은 upstream 동작(엄격한 오류)을 바꾸므로 Naru 전용 패치로 두고 README에 근거를 쓴다.

---

## 6. 작업 패키지 상세 (표의 순서)

### WP1 — 화면 정지 감지 + 오류 주입 벤치 (M, 승인 불필요)
- 목표: §5.3 D1–D3을 이벤트로 만들고, 재현 가능한 오류 주입 환경을 만든다.
- 단계
  1. 테스트벤치 패치 `patches/testbench/0004-gfx-fault-injection.patch`(Naru-Scope: test-server). shadow 서버가 환경변수 `SHADOW_FAULT=…`로 다음을 일정 시각에 주입한다.
     - (a) 깨진 H.264/HEVC AU
     - (b) 확정되지 않은 codecId(예: AVC444 미확정 세션에 0x000F)
     - (c) 표면 밖 좌표
     - (d) 모르는 cmdId 0x001C
     - (e) 서버 쪽 GFX 채널 정지(프레임 전송 중단)
     - (f) `ERRINFO_GRAPHICS_SUBSYSTEM_FAILED`로 세션 종료
  2. 파사드에 `naru_event_gfx_stalled(kind)` 콜백과 HUD 행을 추가한다.
  3. naru-probe에 `--expect-recovery` 같은 검사를 넣는다.
- 파일: `Sources/NaruEngine/naru_stats.c`, `naru_session.c`, `naru_internal.h`, `include/naru.h`(공개 API), `Tools/naru-probe/main.swift`.
- 검증: 6종 주입마다 감지 이벤트가 1초 안에 나오는지. 정상 세션 30분 동안 오탐 0인지(로컬 + 실기 읽기 전용).
- 위험: 낮음(관측만). 서버 빌드는 `build/research-codec/srv-*` 절차를 재사용한다.

### WP2 — 폴백 사다리 (M, 승인 불필요)
- §5.3 복구 1–5. 엔진 자동 재연결 경로와 앱 재연결(`switchDisplayMode`) 두 곳 모두에 적용한다.
- 파일: `naru_session.c`(재연결 전 settings 조정, 실패 코덱 기록), `RDPSession.swift`, `SessionWindowController.swift`(조용한 재연결 재사용), `ConnectionArguments.swift`(강등 단계별 인자), 프로필에 "최근 실패 코덱" 저장.
- 검증
  - WP1 시나리오마다 "세션 유지 + 3초 안에 화면 복구 + 강등이 기록됨".
  - storm guard 회귀(다른 기기 로그인 시나리오는 여전히 "unstable")를 확인한다.
  - 실기: 정상 세션에서 사다리가 한 번도 발동하지 않는지(HUD).
- 위험: 중간. 재연결 루프의 조건이 바뀐다. 오탐이면 불필요한 재연결이 생기므로 D3의 임계값은 보수적으로 둔다.

### WP3 — 엔진 패치 0012 rdpgfx 관용 처리 (S–M, 승인 불필요)
- `rdpgfx_main.c`: `default` cmdId는 건너뛰고 WARN. 허용 안 된 codecId는 OK로 버리고 카운터를 올린다.
- `gfx.c`: `is_within_surface` 실패와 ClearCodec/Planar 실패는 그 명령만 버리고 카운터를 올린다. Progressive 컨텍스트 실패는 그대로 오류로 둔다(자원 문제).
- `h264.c`/`hevc.c`: 디코드 오류 카운터 접근자.
- 검증: upstream `TestFreeRDPCodec*` 전부, ASan/UBSan, WP1 주입 시 채널이 닫히지 않음, H.264 출력 비트 일치(`hevc.md` 방식).
- 위험: 중간. "버린 명령" 뒤 화면 잔상이 생길 수 있는데, 이는 WP2의 1단계(다시 그리기)로 메운다.

### WP4 — 코덱 정책 모드 (S, 승인 불필요)
- §5.1 표. `PerformanceSettings.codec`에 `.smooth`, `.sharpText`를 추가하거나 별도 `codecPolicy`를 둔다(기존 값 디코드 호환 유지). 한국어 설명문은 "글자가 조금 번질 수 있지만 끊김이 적습니다" 식으로 쓴다.
- 검증: `ConnectionArguments` 단위 테스트. 로컬 HEVC 서버에서 "부드러움 우선"은 11.5 flags에 0x2000이 없고 0x400이 있어야 한다(로그 `rdpgfx_caps_flags_str`).

### WP5 — 실기 HEVC 실험 (S, **사용자 승인 필요**)
- §2 전체. WP1–WP2 이후에 하는 것을 권장한다(Server 2022류처럼 첫 프레임에서 끊는 경우의 대비).
- 결과는 `Tools/winhost/README.md`의 크기 한계 표 옆에 "HEVC" 열로 추가한다.

### WP6 — HEVC 세션의 크기 정책 (M, WP5 결과 필요)
- 지금 `h264Session`은 **크기로 예측**한 값이다(코드 `SessionWindowController.swift:731, 898`). 확정 코덱(stats의 caps와 마지막 codecId)을 기준으로 바꾸고, 한계는 호스트별로 학습해서 기록한다(예: "이 호스트는 HEVC면 4112×2582도 영상 코덱").
- HEVC 세션이면 4096 벽 재연결(`modeSwitchNeeded`)을 생략한다. WP5에서 라이브 리사이즈가 안전하다고 확인된 경우에만 그렇게 한다.

### WP7 — Windows HEVC 덤프 재생 (S, **다운로드 승인 필요**)
- #13833 첨부 `freerdp-hevc420-dumps.zip`, `freerdp-hevc444-26h1-dumps.zip`(이슈에 따르면 암호는 지움)을 `build/research-codec/dumps/`의 새 빈 디렉터리에 받는다.
- naru-probe에 `/dump:replay`를 넘기거나 작은 xfreerdp 수준 하네스를 쓴다.
- 확인: 프레임 수 일치, 디코드 오류 0, AUD/`frameAttributes`/matrix 0 4:4:4 처리.
- 실기 실험 없이 "실제 Windows 비트스트림" 위험을 없애는 가장 싼 방법이다.

### WP8 — 망 쪽 끊김 (M, 승인 불필요)
- 코덱 밖이지만 사용자 불만("튕김")과 직결된다.
  - `udp-stats.md`의 미측정 항목(UDP 조용히 차단, 중간 끊김)을 로컬 릴레이로 잰다.
  - 세션 중 UDP 터널이 죽으면 지금은 재연결이다(`HANDOFF.md` §0e). 재연결 시간을 줄이는 방안과 TCP 전환 가능성을 검토한다.
  - 자동 재연결 첫 시도 지연과 `autoReconnectMaxRetries`(20, 코드 `ConnectionProfile.swift:561`)의 체감을 측정한다.

### WP9 — AV1 (L, 보류, **승인 필요**: meson 설치, dav1d·libaom 소스 다운로드)
- §3.4. FreeRDP 서버를 쓰는 사용 사례가 생기면 착수한다.

### WP10 — FreeRDP 3.35 추적 (M)
- 출시되면 §4 표대로 패치를 다시 적용하고 0004부터 손본다. 회귀는 `hevc.md`, `perf.md`, `hdr.md`의 하네스 묶음으로 확인한다.

---

## 7. 측정 재현 방법

- VideoToolbox 능력: `cd build/research-codec && swiftc -O vtprobe.swift -o vtprobe && ./vtprobe` (하드웨어 필수), `./vtprobe --sw` (H.264 아무 디코더).
- HEVC 종단 간: §1.5 명령. 서버 `build/research-codec/srv-build/server/shadow/cli/freerdp-shadow-cli`, 클라이언트 `.build-research-codec/out/Products/Release/naru-probe`. 포트는 35100–35199를 쓰고 pid로 종료한다. 이번에 띄운 서버(35101–35103)는 모두 종료했다(`pgrep` 확인).
- 로그: `build/research-codec/{vtprobe.log, vtprobe-sw.log, e2e-hevc-1080.log, e2e-hevc-4112.log, e2e-hevc-8k.log, srv-*.log, srv-build.log, probe-build.log}`.

## 8. 모르는 것

- Windows 26300 호스트가 두 레지스트리 값으로 HEVC를 보내는지, 그리고 **4112×2582와 다중 모니터에서 HEVC를 유지하는지**(WP5).
- 값 적용에 재부팅이 필요한지, 새 연결만으로 되는지.
- Windows가 GFX 채널이 닫힌 세션에 어떻게 반응하는지, Refresh Rect / Suppress Output 토글에 GFX 키 프레임으로 응답하는지.
- 실제 Windows HEVC 비트스트림이 우리 디코더로 문제없이 풀리는지(WP7).
- dav1d의 M1 Max 실측 성능과 라이선스 원문(이번에 확인하지 않음).
- 3.35.0 출시일과 최종 변경 목록, 0003/0007/0010의 upstream 중복 여부.
- 이 Mac 외의 Mac(Intel, M3+)에서의 H.264/HEVC/AV1 하드웨어 한계. 위 표는 M1 Max 한 대 값이다.
