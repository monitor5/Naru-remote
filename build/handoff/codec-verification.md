# 코덱 검증: HEVC / AV1 / 코덱 선택 (2026-12-17 20:55 KST, codec 에이전트)

범위: HEVC 엔진 검증 공백 메우기, 코덱 실패 처리(엔진·파사드 + Swift 최소), 코덱 설정 → 실제 코덱 매핑, HEVC 크기 정책, AV1 감사·빌드·검증.
엔진 변경은 **패치 0015, 0016**(새로 만듦). 스테이징 엔진은 `build/xcframework-codec/FreeRDP.xcframework`(0001–0016, `WITH_GFX_AV1=ON`). `Frameworks/`는 건드리지 않았다.
실제 호스트: 읽기 전용 프로브 16회(각 4–9초, 입력 없음, 단일 모니터, `-clipboard`, `build/winhost/probe.sh` LOCK). 로그 `build/winhost/logs/codec-*.log`.

## 0. 내려받은 것 (사용자 승인 후, 공식 배포처만)

| 파일 | 버전 | URL | 크기 | SHA-256 | 검증 |
|---|---|---|---|---|---|
| dav1d-1.5.5.tar.xz | 1.5.5 | https://downloads.videolan.org/pub/videolan/dav1d/1.5.5/dav1d-1.5.5.tar.xz | 1,051,484 B | `ca96b1d0ba3f01f55de7231d775892b64994ba061aaeeaaa4f662a390b3abf9e` | VideoLAN `.sha256`와 일치 |
| dav1d-1.5.5.tar.xz.sha256 | – | 같은 위치 + `.sha256` | 85 B | – | 위 검증용 |
| meson-1.12.1.tar.gz | 1.12.1 | https://github.com/mesonbuild/meson/releases/download/1.12.1/meson-1.12.1.tar.gz | 2,524,665 B | `ab0a6ca09f8ef70c564c8241fb5a23957886a0b53fb58412b5e07eaf07dba743` | GitHub 릴리스 자산 digest와 일치 |
| libaom-3.15.3.tar.gz | 3.15.3 | https://storage.googleapis.com/aom-releases/libaom-3.15.3.tar.gz | 6,632,070 B | `12c01dc731ed7b5a999e28120b45bf58a002ba3435a4ba2cfbc1e084a27c9c04` | 공식 `.sha256` 없음(`.asc`만) → 첫 다운로드 값 고정(TOFU). 테스트 서버 전용, 앱에 안 들어감 |

버전 확인용으로 디렉터리 목록 3개(videolan dav1d 목록, aom-releases 목록, meson latest 리다이렉트, GitHub API 릴리스 JSON)를 읽었다. 그 밖에 받은 것 없음. 위치: `build/deps-src/dl/`, 풀어 둔 소스 `build/deps-src/{dav1d-1.5.5,meson-1.12.1,libaom-3.15.3}`. meson은 설치하지 않고 `python3 build/deps-src/meson-1.12.1/meson.py`로 제자리 실행. Homebrew·pip·sudo 없음.

## 1. 점검표 (먼저 있던 증거는 인용, 새로 잰 것만 이번 작업)

| 항목 | 상태 | 근거 |
|---|---|---|
| HEVC 4:2:0/4:4:4 디코드 정확도(PSNR, 색 패치) 640×360–4K | 기존 검증 | `hevc.md` (harness, 47–49 dB, 패치 ±2) |
| 파라미터 셋 변경·4:2:0↔4:4:4 전환(한 컨텍스트) | 기존 | `hevc.md` edge-asan |
| 홀수 크기·크롭 | 기존 | `hevc.md` odd-asan |
| 10-bit(Main10) | 기존 1회 + 0011 | `hevc.md`, `hdr.md` §6 |
| ASan/UBSan 퍼즈(HEVC 3000×2), leaks | 기존 | `hevc.md` fuzz-asan |
| 업스트림 TestFreeRDPCodecH264(HEVC 포함) | 기존 | `hevc.md` |
| HW 한계(H.264 4096×2304, HEVC 8192×4320) | 기존 | `build/research-codec/vtprobe.log` |
| 로컬 종단 HEVC 1080p/4112/8K 디코드 ms | 기존 | `research-codec-roadmap.md` §1.5 |
| 실기 HEVC: 1080p, 4112×2582, 라이브 리사이즈 | 기존 | `build/winhost/README.md` 마지막 절, roadmap §2.5 |
| GPU 후처리 경로/색 공식(H.264) | 기존 | `perf.md`, `hdr.md` §6.1 |
| **실기 HEVC 색(범위·행렬) vs AVC444v2** | **이번** | §2.1 |
| **디코드 실패·손상 프레임 동작, 통계, 복구** | **이번** (버그·공백 발견, 수정) | §2.2 |
| **소프트웨어 디코드 경로** | **이번** | §2.3 |
| **코덱 설정 → 실제 코덱(실기·로컬)** | **이번** (AVC420 불가 판정) | §3 |
| **HEVC 크기 정책(코덱 인지)** | **이번** (구현, GUI 실행 미검증) | §4 |
| **AV1 감사·VT 프로브·빌드·E2E·퍼즈·성능·폴백** | **이번** | §5 |
| HEVC 4:4:4 와이어(서버가 보내는 것) | 미검증 | Windows는 4:2:0만 보냄, 테스트 인코더 4:2:0 전용 |
| 세션 재연결 후 HEVC 유지 | 부분 | 실기 프로브마다 새 연결로 HEVC 재확정; 자동 재연결 경로는 미측정 |
| 다중 모니터 + HEVC | 미검증(승인 필요) | 크기 정책은 다중 모니터에서 기존 H.264 규칙 유지 |

## 2. HEVC

### 2.1 실기 색 (프로브 `codec-auto-colour`, `codec-avc444-colour`, 1920×1080 정적 데스크톱)
- Windows 11 26300 HEVC 4:2:0 스트림의 SPS VUI(`WLOG_FILTER=com.freerdp.codec:DEBUG`, 연결 확정 뒤 줄): **8-bit, 4:2:0, full range, primaries 1 / transfer 1 / matrix 1 (BT.709)**. 우리 경로의 가정(FreeRDP 정수 BT.709 full range, VUI 무시)과 일치.
- 같은 화면 HEVC 4:2:0 vs AVC444v2 PNG 비교(`build/codec-tests/pngcmp`): 흰색 133만 px 평균 차 −0.05, 주요 평면색 8개 평균 차 ≤ ±1.9 레벨. 범위 오해석(limited→full)이면 흰색이 ≈20 레벨 어긋났을 것 → **색 정확함**. 최대 차 ≈20은 4:2:0 글자 가장자리(예상).
- 재실행: 위 두 프로브 명령은 §8.

### 2.2 디코드 실패 → 지금까지는 무엇이 일어났나, 무엇을 고쳤나
**발견 1 (실기, 중요)**: HEVC 그림 하나를 잃으면(클라이언트 쪽 주입, `NARU_TEST_CORRUPT_VIDEO=@3`) **그 뒤 모든 프레임이 실패**(P 프레임, IRAP 대기). 7초 동안 67/67 실패, 화면은 검게 남음. 퍼사드가 Refresh Rect를 1초마다 보냈지만(8회) **Windows는 키 프레임을 보내지 않았다**. Suppress Output 끔→켬(2초)도 효과 없음(`codec-corrupt-suppress4`: 4 s 억제, 6 s 재개, 9 s까지 실패 78회). 기존 코드는 이 상태를 전혀 몰랐다(gdi가 실패를 OK로 바꿈). → **새 연결만이 복구 수단.**
**발견 2**: 로컬 shadow 서버는 같은 주입 뒤 약 1초 안에 복구(28 실패 후 정상, Refresh 1회).
**발견 3 (버그, 수정)**: `naru_stats.c`가 HEVC 4:4:4 codecId를 0x11로 알고 있었다(실제 0x12). HUD가 "Other"로 표시하고 HW 확인·실패 집계에서 빠졌음.

구현:
- 패치 **0015**: gdi의 "ignoring update" 5곳(AVC420/AVC444/HEVC/AV1/AV2)에서 `rdpGdi.codecDecodeErrors++`, `lastDecodeErrorCodecId`. 동작은 그대로.
- 파사드(`naru_stats.c`): 명령 전후로 카운터 비교 → `naru_stats` 3차 필드 `codec_failures`, `codec_failures_run`, `codec_failures_run_max`, `last_failed_codec`, `gfx_channel_closed`(연결 중 GFX 채널 닫힘 = 정지 화면), `refresh_requests`. 실패하면 프로토콜 스레드 타이머가 Refresh Rect(전체 데스크톱)를 보냄(1초 간격, 한 실패 구간에 최대 3회 — Windows는 응답하지 않으므로 회선 조용히). 0015 없는 엔진(지금 `Frameworks/`)에서도 컴파일됨(오류 반환만 집계).
- 시험용: `NARU_TEST_CORRUPT_VIDEO=<n>`(n번째마다) / `=@<n>`(n번째 하나만) — AVC420/HEVC/AV1 명령 길이를 반으로 잘라 gdi에 넘김(서버에 아무것도 안 보냄).
- Swift(최소): `RDPSession.videoCodecState()` 읽기 접근자; `SessionWindowController.noteVideoCodec()`(2초 타이머 `updateGrade`에서 호출): 실패 구간이 연속 두 틱(≥2 s) 이어지거나 `gfx_channel_closed`가 늘면 **조용한 재연결**(`switchDisplayMode()` 재사용, 1분에 최대 1회). 실패 코덱이 AV1이면 그 호스트에서 AV1을 일주일 끔(`HostCodecMemory.noteAV1Failure`). **GUI에서 실제로 돌려 보지는 못했다**(naru-probe는 이 창 코드를 안 탐) — §7.
- naru-probe stats 줄에 `fail= run= runmax= lastfail= gfxclosed= refresh=` 추가.
- 남은 것(설계만): 같은 호스트에서 HEVC 실패 재연결이 반복되면 `HEVC:off`로 강등(roadmap §5.3 3단계). 지금은 재연결만.

### 2.3 소프트웨어 경로 (Mac에 HEVC 하드웨어가 없을 때)
0015의 `FREERDP_VT_DECODER=software`로 강제(VT `EnableHardwareAcceleratedVideoDecoder=false`, 엔진 내장 64×64 프로브도 소프트웨어로 통과 → HEVC 광고 유지). 로컬 HEVC 서버, 패턴 콘텐츠:

| 크기 | HW 디코드 ms | SW 디코드 ms | 결과 |
|---|---|---|---|
| 1920×1080 | 1.96–2.03 | 1.76–1.85 | 둘 다 HEVC 4:2:0, 실패 0 |
| 2560×1440 | 3.45–3.53 | 2.62–2.68 | 〃 |
| 4112×2582 | 5.36–5.62 | 4.39–4.45 | 〃, CPU(10 s) user 0.55 s 양쪽 동일 |

해석: 테스트 패턴은 비트가 아주 적어(≈100 kbit/s) 소프트웨어도 싸다. 실제 데스크톱(1–5 Mbit/s)의 SW 비용은 미측정. "실패 없이 동작"은 확인. (wall ms가 SW에서 더 짧은 것은 동기 CPU 디코드 대 HW 큐 지연 차이.)

## 3. 코덱 설정 → 실제 코덱

`PerformanceSettings.Codec`에 `.hevc`, `.avc444`, `.av1` 추가(ConnectionProfile.swift 열거형만, 기존 값 디코드 호환). 인자는 `ConnectionArguments.swift` 코덱 절만 수정. AV1은 Naru 전용 인자 `/naru-av1:off|auto|on`(파사드가 FreeRDP 파싱 전에 빼냄 — AV1 없는 엔진에서 `/gfx:AV1`은 파싱 오류이므로).

| 설정 | `/gfx:` | 실기 Windows 11 (확정 caps → 코덱) | 로컬 shadow |
|---|---|---|---|
| auto | `AVC444:on,AVC420:on,HEVC:on,progressive:on,RFX:on` + `/naru-av1:auto` | 0xb0200 → **HEVC 4:2:0** hw (레지스트리 2개 설정된 호스트) | AVC444v2 (shadow는 AVC 우선) / AV1 서버면 1080p에서 AV1 |
| hevc | `AVC444:off,AVC420:on,HEVC:i420,…` | 0xb0200 → **HEVC 4:2:0** hw | AVC444v2 (shadow 특성) |
| avc444 | `AVC444:on,AVC420:on,HEVC:off,…` | 0xb0200 → **AVC444v2** hw | AVC444v2 |
| avc420 | `AVC444:off,AVC420:on,HEVC:off,…` → 파사드가 RDPGFX 8.0/8.1만 광고 | **0x80105, flags에 AVC420 없음 → ClearCodec 132 + Progressive 28, H.264 0** | **0x80105 → AVC420** hw |
| progressive | `AVC444:off,AVC420:off,HEVC:off,…` (HEVC:off 추가) | 미측정 | (테스트 서버가 클라이언트 flag를 무시하고 HEVC를 확정해 HEVC가 옴 — 서버 쪽 버그) |
| legacy | `-gfx` | 변경 없음, 미측정 | – |
| av1 | auto와 같은 `/gfx` + `/naru-av1:on` | FRDP_1 광고해도 0xb0200 → HEVC, 변화 없음 | 0x10000 → AV1 |

**AVC420 결론(실측)**: Windows 11 26300에서는 진짜 4:2:0 H.264 세션을 만들 방법이 없다. 10.x/11.x는 AVC444를 거부할 수 없고(`HEVC:off`면 AVC444v2), 8.1은 AVC420_ENABLED를 보내도 서버가 그 flag 없이 확정한다(small-cache 끄면 8.0 확정, 10.x + `thin-client`도 AVC444v2 — 프로브 `codec-avc420{,b,c,-thin,-thin10}`). 그래서 `.avc420`은 "8.1 = AVC420을 지원하는 서버(FreeRDP 계열)에서만 4:2:0, Windows 11에서는 H.264 없음"으로 두고 설명문을 바꿨다("H.264 4:2:0 only (Windows 11 then sends no H.264)"). **최적화 프리셋(optimizer 에이전트)은 Windows 호스트에 `.avc420`을 고르면 안 된다.** "적은 비트·부드러움"은 `.avc444`(실측 1080p에서 HEVC보다 비트 40 % 적음) 또는 큰 화면이면 `.hevc`.
- 파사드 규칙(`naru_codec.c naru_codec_apply_policy`): H264 on, AVC444 off, HEVC off, AV1 off, `/gfx:mask:` 없음 → `GfxCapsFilter`로 8.1 초과 capset 제외. 비트 위치는 `rdpgfx_is_capability_filtered`의 목록 순서(AV1/AV2 빌드면 한 칸씩 밀림 — 매크로로 계산).
- 참고: 클라이언트는 서버가 확정한 flag만 보고 HEVC를 허용한다(광고 안 한 HEVC도 받아들임, `rdpgfx_main.c:819-838`). 디코드 가능하므로 관용으로 두었다.

## 4. HEVC 크기 정책 (roadmap WP6)
- 새 파일 `Sources/NaruModel/HostCodecMemory.swift`: 호스트(host:port)별 "HEVC를 보냄" 30일 기억(UserDefaults), AV1 실패 7일 기억, `Codec.allowsVideoCodec` / `offersHEVC`.
- `SessionWindowController.swift` 변경(정확히):
  1. `codecAllowsH264` → `profile.performance.codec.allowsVideoCodec`(새 값 포함).
  2. 새 `hevcSession`: 연결 중이면 stats 코덱이 "HEVC…"인지, 연결 전이면 HEVC를 광고하는 설정이고 이 호스트가 HEVC를 보낸 기록이 있는지.
  3. `modeSwitchNeeded`: `hevcSession && !multiActive`면 nil(4096 벽 재연결 생략). 다중 모니터는 HEVC 미측정이라 기존 규칙.
  4. HUD "H.264 unavailable at this size" 꼬리표: HEVC 세션이면 안 붙임.
  5. `desiredDisplay`: `.preferH264`의 축소를 HEVC 세션/HEVC 호스트에서는 생략.
  6. `updateGrade()` 첫 줄에서 `noteVideoCodec()`(기억 갱신 + §2.2 복구).
  7. 저장 프로퍼티 3개(`codecFailuresSeen`, `gfxClosedSeen`, `lastCodecRecovery`).
- 근거: 실기 4112×2582 HEVC 64 fps, 1080p→4112 라이브 리사이즈 유지(README). **앱 GUI로 재연결 생략을 실제로 돌려 보지는 않았다** — `build/winhost/onscreen-realhost.sh`를 auto 코덱으로 다시 돌리면 4096 넘는 리사이즈에서 "display-mode reconnect" 로그가 없어야 한다(§7 요청).
- VT 한계를 런타임에 묻기: H.264 한계는 실제 SPS로 세션을 만들어야 드러나고(-12911) 프로브 비용이 크다(vtprobe는 인코드→디코드). 상수(4096 폭, 36,864 MB) 유지, HEVC는 크기 상한을 두지 않음(측정 8192×4320까지 HW). AV1은 `VTIsHardwareDecodeSupported('av01')` 런타임 확인(§5).

## 5. AV1

### 5.1 VideoToolbox 프로브 (macOS 27.0.1, M1 Max) — `build/codec-tests/av1/vtav1probe.c`, 로그 `vtav1probe.log`
`VTIsHardwareDecodeSupported(av01)=0`. libaom으로 만든 실제 1280×720 키 프레임 + av1C 형식 설명(생성 성공)으로 `VTDecompressionSessionCreate`: 명세 없음 / HW 필수 / SW만 — **세 가지 모두 -12906(kVTCouldNotFindVideoDecoderErr)**. → **이 Mac의 macOS에는 VT로 쓸 수 있는 AV1 디코더(하드웨어·소프트웨어)가 없다.** dav1d가 필요하다는 계획은 그대로.

### 5.2 코드 감사 (av1.c, av1_videotoolbox.c, rdpgfx FRDP_1, gdi AV1)
- 경계: `areRectsValid`가 디코드된 그림 크기로 사각형을 검사, 변환은 min(그림, 표면) — 안전. VT 경로 OBU 파서는 전체 TU를 먼저 검증(leb128 길이 > 남은 크기면 거부). 퍼즈로 확인(§5.4).
- 색: dav1d·VT 모두 샘플을 그대로 넘기고 FreeRDP full-range BT.709로 변환. FreeRDP AV1 인코더(libaom)도 full-range BT.709로 YUV를 만든다 → 일관. 로컬 E2E 색 패치 ±3 레벨(§5.3).
- 4:4:4: 클라이언트는 AV1:on이면 `AV1_I444_SUPPORTED` 광고(프로파일 1). 하네스로 4:4:4 디코드 49 dB 확인.
- 실패 처리: "ignoring update"(채널 유지) → 0015로 집계. shadow 서버도 키 프레임을 다시 보내지 않아 손상 하나로 영구 실패(로컬 6초 121/121 실패) → Swift 재연결 + AV1 끄기 기억이 필요(구현).
- 스레드: dav1d가 n_threads=1 → 4K에서 20 ms 이상. **수정(0016)**.
- 메모리: 디코더 컨텍스트도 인코더용 YUV 버퍼(5 B/px, 4K면 41 MB)를 할당 → **수정(0016)**.
- 크기 폭탄: 시퀀스 헤더가 표면보다 훨씬 큰 크기(최대 65536²)를 말하면 그대로 할당 → **수정(0016, frame_size_limit = 2×표면 픽셀)**. 하네스: 640×360 표면에 4096×4096 키 프레임 → 거부(rc −1).
- 퍼즈 복구 58/60 → dav1d가 잘못된 TU 잔여 데이터를 다음 키 프레임에 이어 붙임 → **수정(0016, 실패 시 `dav1d_flush`)**, 60/60·100/100.
- `naru_stats` HW 표시: AV1은 `dec=?`(HW 플래그를 읽지 않음) — 이 Mac은 항상 소프트웨어. 사소, 미수정.

### 5.3 빌드·종단 검증
- `scripts/build-deps.sh`: `WITH_AV1=1`이면 meson(제자리) + dav1d 1.5.5 정적(arm64, 14.0, NEON, 도구·테스트 없음) → `build/deps/lib/libdav1d.a`(1.09 MB). `WITH_AOM=1`이면 libaom 3.15.3 정적 → `build/deps/aom`(테스트 서버 전용). 기본값 0 → 기본 빌드 변화 없음.
- `scripts/build-freerdp.sh`: `WITH_GFX_AV1`(기본 **OFF**, env로 ON) → `-DWITH_GFX_AV1 -DWITH_DAV1D`, 그때만 `PKG_CONFIG_PATH`에 build/deps 앞세움, `libdav1d.a`를 병합. VideoToolbox AV1(M3+)은 cmake가 자동으로 켬. Homebrew 경로 0(strings 확인).
- 크기: 정적 아카이브 17.9 → 19.0 MB(+1.1 MB), 앱 바이너리 증가는 그 이하(링커가 쓰는 부분만).
- 스테이징: `build/xcframework-codec/FreeRDP.xcframework` = 0001–0016 + AV1 ON. 병합할 때 `WITH_GFX_AV1=ON`으로 빌드하거나 스크립트 기본값을 ON으로 바꾼다(권장, 사용자 결정 "서버가 제안할 때만"이 앱 쪽 auto로 구현돼 있으므로 엔진에 AV1이 있어야 한다).
- 로컬 AV1 서버: `build/codec-tests/build-av1-server.sh`(research srv-src + WITH_GFX_AV1 + libaom), 실행은 `local.sh … "/gfx-av1"`.
- E2E: capset 0x10000(FRDP_1) 확정, 코덱 AV1, 60 fps, 실패 0. 색: 정적 패턴 progressive(무손실) vs AV1 PNG — 빨강 −3/0/−2, 노랑 −2, 회색 64 −1 레벨(그 밖 차이는 패턴 안 움직이는 시계 부분).
- 성능(M1 Max, dav1d, full-motion 패턴, 4 스레드 = 0016 기본; 괄호는 1 스레드 = 업스트림):

| 크기 | 비트레이트 | AV1 SW ms/frame | HEVC HW ms/frame |
|---|---|---|---|
| 1920×1080 | 5–6.5 Mbit/s | 7.7–8.1 (11.0–11.6) | 2.1 |
| 2560×1440 | 3.6–4.0 | 8.3–8.7 | – |
| 3008×1692 | 3.0–3.4 | 9.6–9.9 | – |
| 3840×2160 | 1.6–2.4 | 11.2–12.7 (20.1–22.7) | 5.0 |
| 5120×2880 | 1.2–4.1 | 14.3–19.6 (32–94) | – |

하네스(ASan/O1, 낮은 비트): 1080p 4:2:0 2.45 ms, 4:4:4 3.05 ms.

### 5.4 ASan/UBSan (`build/codec-tests/av1/mk.sh`, `av1harness`)
av1.c·av1_videotoolbox.c·하네스 계측, 나머지 스테이징 엔진. quality 1280×720 / 641×359 / 1920×1080 × 4:2:0·4:4:4: 실패 0, 4:4:4 최소 PSNR 45.8–49.4 dB, 4:2:0 21.6–26.5 dB(1-px 색 줄무늬 띠 때문, 예상), 색 패치 최대 2 레벨. 퍼즈 3000+3000+5000 TU(비트 뒤집기, 자르기, 쓰레기, leb128 길이 거짓, 0바이트, OBU 종류 변경): **ASan/UBSan 보고 0**, 키 프레임 복구 100 %. (macOS ASan은 leak 검사 미지원.)

### 5.5 앱 정책 (사용자 결정: "서버가 제안할 때만")
- `auto` → `/naru-av1:auto`: 파사드 `naru_codec_pre_connect`가 연결 시점 크기로 판단 — VT AV1 하드웨어가 있으면(M3+) 광고, 없으면 데스크톱 ≤ 2560×1600(4.1 MP)일 때만 광고(위 표: 그 크기까지 ≤ 9 ms, 60 fps 예산의 절반). 더 크면 광고하지 않아 서버가 H.264/HEVC 하드웨어 코덱을 고른다. 서버가 고를 때만 AV1이 쓰인다.
  - 로컬 AV1+AVC 서버: auto 1080p → AV1, auto 3840×2160 → AVC444v2 hw, off → AVC444v2, on 4K → AV1 (`av1pol-*`).
  - 실기 Windows: FRDP_1 광고 有/無 → 같은 확정(0xb0200, HEVC 4:2:0 hw), 연결 0.126 / 0.118 s, error·fail 줄 수 31 / 32(인증서 경고 등 같은 종류) (`codec-av1adv-{on,off}`).
- `av1` 설정 → 항상 광고. 다른 설정 → 광고 안 함.
- 실패 폴백: AV1 실패 구간 ≥2 s → 조용한 재연결 + 그 호스트 AV1 7일 끔(다음 인자 `/naru-av1:off`, `.av1` 설정이면 auto로 낮춤).
- THIRD_PARTY_NOTICES.md에 넣을 문구(병합 시): "dav1d 1.5.5 — Copyright © 2018-2025 VideoLAN and dav1d authors, BSD 2-Clause License (전문 동봉)". libaom은 앱에 포함하지 않으므로 불필요(테스트 서버 전용; BSD-2 + AOM Patent License 1.0).

## 6. 버그·수정 요약
1. `naru_stats.c` HEVC444 codecId 0x11→0x12 (HUD "Other", HW 확인 누락).
2. 디코드 실패를 아무도 모름 → 0015 + 파사드 통계 + Refresh + Swift 재연결.
3. Windows HEVC 손상 후 영구 정지(실측) → 재연결 폴백.
4. `.progressive` 설정에서 HEVC가 꺼지지 않음 → `HEVC:off` 추가.
5. `.avc420`이 실제로는 AVC444v2 → 8.1 필터(Windows 11은 그러면 H.264 없음, 문구로 명시).
6. AV1: 단일 스레드, 디코더에 41 MB 낭비, 크기 폭탄, 손상 뒤 잔여 데이터 → 0016.

## 7. 오케스트레이터에게 요청
- 병합: 0015·0016 적용(0015는 0012가 gfx.c를 바꾸면 hunk 재확인 — 내 hunk는 "ignoring update" 5줄 + 함수 하나), 엔진을 `WITH_GFX_AV1=ON`으로(또는 기본값 ON), `THIRD_PARTY_NOTICES.md`에 dav1d.
- GUI 검증(화면 필요): (a) auto 코덱 + 실기 원 해상도 전환(`build/winhost/onscreen-realhost.sh`)에서 4096 초과 시 재연결이 없어야 함(HEVC 세션), (b) `NARU_TEST_CORRUPT_VIDEO=@3`로 앱을 띄워 2–4 s 안에 "codec recovery reconnect" 로그 + 화면 복구. 둘 다 이번에 못 돌림.
- optimizer 에이전트에: Windows 호스트 프리셋에 `.avc420` 금지(§3), "부드러움"=`.avc444`(1080p) / `.hevc`(4096 초과).
- `switchDisplayMode()`가 띄우는 알림 문구가 "표시 모드 전환"이라 코덱 복구 때 어색함 — 창 트랙 소유자가 별도 문구를 원하면 `noteVideoCodec()`에서 바꿀 것.

## 8. 재실행
- 로컬: `build/codec-tests/local.sh <label> <port 35100-35199> <서버 옵션> <WxH> [probe…] -- [FreeRDP…]` (env `SERVER`, `PROBE`, `MOTION=full|bar|0`, `NARU_TEST_CORRUPT_VIDEO`, `FREERDP_VT_DECODER`, `FREERDP_AV1_THREADS`). HEVC 서버 기본, AV1은 `SERVER=build/codec-tests/av1-srv-build/server/shadow/cli/freerdp-shadow-cli … "/gfx-av1"`.
- 스테이징 엔진 프로브: 패키지 사본(`Sources` 심볼릭 링크 + `Frameworks/FreeRDP.xcframework` → `build/xcframework-codec/…`)에서 `swift build --product naru-probe` (내 사본: `/private/tmp/claude-501/s/040464070820/scratchpad/codec/pkg`).
- 실기 색: `NARU_PROBE=<위 probe> WLOG_LEVEL=WARN WLOG_FILTER="com.freerdp.codec:DEBUG" build/winhost/probe.sh codec-auto-colour --seconds 4 --size 1920x1080 --png build/codec-tests/shots/real-auto.png -- "/gfx:AVC444:on,AVC420:on,HEVC:on,progressive:on,RFX:on" /multitransport:tcp-only -clipboard`, `HEVC:off`로 한 번 더, `build/codec-tests/pngcmp a.png b.png`.
- AV1 하네스: `build/codec-tests/av1/mk.sh && build/codec-tests/av1/av1harness quality 1920 1080 1 30 | fuzz 3000 1 | big`.
- 엔진: `WITH_GFX_AV1=ON FREERDP_OUT=build/xcframework-codec/FreeRDP.xcframework FREERDP_BUILD_DIR=build/freerdp-codec scripts/build-freerdp.sh`.

## 9. 미검증으로 남은 것
GUI에서의 재연결 생략·복구 재연결(§7), 다중 모니터 HEVC, HEVC 4:4:4 와이어, 실제 데스크톱 콘텐츠의 HEVC 소프트웨어 CPU 비용, AV1 VideoToolbox 경로(M3+ 없음), 실제 FreeRDP 서버(실데스크톱)로의 AV1, `.progressive`/`.legacy` 실기 확인, 자동 재연결 후 코덱 유지.
