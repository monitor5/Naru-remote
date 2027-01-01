# Naru: Rust로 무엇을 개선할 수 있나 (정성 평가)

작성 2026-12-17. 범위는 평가만이고 코드는 건드리지 않았다. 로컬 프로브를 2회 실행했고, 결과는 아래 §1.3에 정리했다.

표기:
- **[측정]**: 이 프로젝트에서 측정한 값. 출처 파일과 절을 붙인다.
- **[문서]**: 웹 문서. URL을 붙인다.
- **[추정]**: 근거는 적되 측정하지 않은 판단.

## 요약

**결론.** 메모리와 성능에서 Rust가 "언어 효과"로 줄 수 있는 몫은 거의 0에 가깝다 [추정]. 메모리와 CPU를 실제로 쓰는 쪽은 두 가지다.
1. 프레임버퍼 사본. 데스크톱 크기 버퍼가 3~6개 있다.
2. 소프트웨어 코덱의 스레드 풀 잠금 경합.

둘 다 C/Swift 안에서 고칠 수 있다. Rust의 실익은 **신뢰할 수 없는 입력(서버가 보낸 바이트)을 파싱하는 코드의 메모리 안전성**에 있다. 속도가 아니다.

| 영역 | (a) 속도 | (b) 메모리 | (c) 안전성 | 비용 | 판정 |
|---|---|---|---|---|---|
| H.264/HEVC 경로 (VT + Metal) | 없음 | 없음 | 작음 | 큼 | **하지 말 것** |
| Swift 렌더러·프레임 보간 | 없음 | 없음 | 없음 | 큼 | **하지 말 것** |
| 소프트웨어 코덱 (Progressive/RFX/Clear/Planar/NSC) | 언어 효과 ≈0. 스레드·SIMD 작업은 C로 가능 | 없음 | **있음** (서버 바이트 파싱) | 중~큼 | 안전성 목적이면 나중에 시제품 1개 |
| 클립보드 형식 변환 (`naru_clip_convert.c`) | 없음 | 작음 | **있음** | 작음 | **Rust 시제품 1순위** |
| 프로토콜 코어·PDU 파싱 (FreeRDP core) | 없음 (네트워크·파싱 비용이 작다) | 작음 | 큼 | 매우 큼 | 단독 재작성 불가. IronRDP 전면 이전 때만 의미 |
| 우리 C 파사드 (`naru_session.c` 등) | 없음 | 없음 | 작음 (TSan·leaks 검증 완료) | 중 | 하지 말 것 |
| 드라이브/USB/오디오 채널 | 없음 (I/O 대기) | 없음 | 중 (경로·IRP 파싱) | 중 | 낮은 우선순위 |
| TLS/CredSSP (OpenSSL → rustls/sspi-rs) | 없음 | 작음 | 중 | 큼 (winpr 결합) | IronRDP 전면 이전 때만 |
| IronRDP 전면 이전 | 불확실. macOS 하드웨어 H.264 디코더 없음 | 불확실 | 큼 | 매우 큼 | **지금은 아님**. 1년 뒤 재평가 |

**Rust 없이 바로 이득이 큰 것** (§5):
1. Progressive/RemoteFX 디코더의 WinPR 스레드 풀 잠금 경합 [측정, 오늘]. 0004가 yuv.c에서 고친 것과 같은 병목이다.
2. 프레임 한 장이 surface → gdi primary → 렌더러 슬롯 → 보간 기록으로 3~4번 복사된다 [코드 확인].
3. 보간의 출력 텍스처와 VT 세션 캐시 [측정, interpolation.md].

## 1. 지금 CPU와 메모리가 어디로 가는가

### 1.1 CPU (구성 요소별)

| 구성 요소 | 수치 | 출처 |
|---|---|---|
| H.264 AVC444 1080p 전체 움직임, GPU 후처리 (기본값) | 클라이언트 CPU 3.55 ms/frame, 7.3 % | [측정] perf.md "End-to-end, GPU vs CPU path" |
| 같은 조건 4K | 7.09 ms/frame | [측정] perf.md 같은 표 |
| AVC444v2 디코드만 (VT 포함, CPU 경로) | 1080p 2.98 ms CPU, 4K 11.51 ms | [측정] perf.md "Client-only decode cost" |
| 렌더러 upload (IOSurface 더티 영역 memcpy) | 1080p 0.44 ms, 1440p 0.76 ms, 4K 1.78 ms | [측정] perf.md "Client capacity" |
| 렌더러 draw (CPU) | 0.1 ms, GPU 0.15–0.44 ms | [측정] perf.md "Client capacity" |
| 클라이언트 처리 한계 | AVC444v2 1080p ≈147 fps, 4K ≈66 fps (GPU 경로, 전체 프레임) | [측정] perf.md "Client capacity" 표 |
| 데스크톱형 작은 갱신 (H.264) | 0.6–1.5 ms/frame | [측정] bench.md TL;DR |
| Progressive 1080p (서버가 전체 surface를 다시 보냄) | 15.6 ms/frame, 60 % | [측정] bench.md "Codec x resolution" |
| Progressive 1080p 전체 움직임 | 22.45 ms/frame, 68 % | [측정] bench.md "Full-screen motion" |
| RemoteFX 1080p | 32.4 ms/frame, 117 % (4K 135 ms) | [측정] bench.md "Codec x resolution" |
| ClearCodec 4112×2582 스크롤 콘솔 (실기) | 64 fps에서 한 코어의 12–27 % | [측정] Tools/winhost/README.md 표 (83행) |
| ClearCodec 다중 모니터 4112×4742 (실기) | CPU 15–37 % | [측정] HANDOFF.md §0g |
| AVC444v2 다중 모니터 3856×4582 (실기) | 디코드 4.2 ms, CPU 50–58 % | [측정] HANDOFF.md §0g. 앱 전체 CPU라서 렌더러·창 3개 포함 |
| Legacy bitmap | 0.59 ms/frame | [측정] bench.md |
| 프레임 보간 | VT/ANE 처리 9–25 ms (다른 장치에서 실행), 우리 GPU 작업은 4K 전체 프레임에서 5–8 ms, 하네스 CPU 5–13 % | [측정] interpolation.md §3b, §5 |
| 프로토콜·TLS·네트워크·ZGFX | 따로 잰 적 없음. H.264 end-to-end(3.55 ms)와 decbench 디코드만 잰 값의 차이 안에 들어 있다 | [측정 없음] perf.md는 "network stack, ZGFX, surface->primary copy" 합으로만 언급 |
| 클립보드 변환 | 3840×2160 PNG → 24 MB DIB에 ≈0.5 s (사용자 동작 시 1회) | [측정] clipboard.md (251행 근처) |
| 드라이브 | 70–125 MB/s, I/O 한계 | [측정] redirection.md (147행 근처) |

### 1.2 메모리

| 항목 | 수치 | 출처 |
|---|---|---|
| 앱 footprint, 보간 끔 | ≈144 MB (세션 10회 열고 닫은 뒤 평탄) | [측정] interpolation.md §7 "Leaks / lifecycle" |
| 2모니터 세션 30회 반복 후 | 118.7 → 120.9 MB | [측정] multimon.md (969행) |
| 보간 켬 | 세션 종료 후 166–309 MB 사이를 오감 | [측정] interpolation.md §7 |
| 보간 추가분 | 1080p +70…120 MB, 4K +240 MB(x2)…+410 MB(x4) | [측정] interpolation.md §5 |
| VT 저지연 보간 세션 캐시 | 프로세스 전역 상주 +~120 MB, 늘지는 않음 | [측정] interpolation.md §7 |
| 7680×4742 데스크톱 한 장 (BGRX) | 146 MB | [측정] multimon.md (399행) |
| 엔진 프로브 RSS, 7680×4742 | 1.30 GB (gdi 146 + GFX surface 146 + progressive 타일 + 프로브 자체 사본 146) | [측정] multimon.md (862행) |
| 렌더러 사본 | 데스크톱 크기 CVPixelBuffer 2장, 리사이즈 대기 중이면 +2장 | [측정/코드] multimon.md (864행), `MetalRenderer.swift` 12–20행 |
| HDR 평면 | 4K에서 66 MB (HDR일 때만) | [측정] hdr.md |
| 엔진만 (naru-probe, 1280×720) | AVC444 48 MB, Progressive 58 MB | [측정, 오늘] §1.3 |
| 배포 앱 | 11 MB. 정적 FreeRDP+OpenSSL 아카이브 `libFreeRDPAll.a` 17.9 MB (링크 전) | [측정] HANDOFF.md §0e, `ls Frameworks` |

데스크톱 한 장을 기준으로 다시 세면 [코드 확인 + 추정]:
- FreeRDP GFX surface 1장: `gdi_CreateSurface`, `vendor/FreeRDP/libfreerdp/gdi/gfx.c:1624`
- gdi primary 1장
- 렌더러 슬롯 2장 (리사이즈 중 +2)
- 보간 기록 ≥4장 + 출력 1–6장

4K(33 MB/장)라면 보간 없이 ≈130 MB, 보간 켜면 ≈330–500 MB가 픽셀이다. 여기서 Rust가 줄일 수 있는 것은 없다. 버퍼 개수를 줄이는 것은 설계 문제다.

### 1.3 오늘 잰 값 (로컬, 헤드리스)

조건: `.build/debug/naru-probe`(Swift 디버그, FreeRDP 릴리스), 10초, 4초 시점에 `sample` 4초. 서버 데스크톱 1280×720.

| 실행 | 결과 |
|---|---|
| 33952 AVC444v2 hw, UDP, 30 fps | CPU 3.5–4.7 %, dec 2–3 ms (한 구간 11 ms), RSS 80 MB, phys_footprint 48 MB |
| 33957 Progressive, UDP, 30 fps | CPU 17.5–17.8 %, dec 5–24 ms, RSS 75 MB, phys_footprint 58 MB |

Progressive 샘플 분석 (`/private/tmp/claude-501/s/773180564591/scratchpad/rust/prog.sample`):
- GFX 스레드(drdynvc) 690샘플 중 464는 `winpr_WaitForThreadpoolWorkCallbacks`에서 대기했다.
- 161샘플(23 %)은 작업을 제출하면서 `CountdownEvent_AddCount → EnterCriticalSection`에서 막혔다.
- 36샘플은 타일→surface 복사(`freerdp_image_copy_no_overlap`)였다.
- 작업자 스레드 하나는 1577샘플 중 542가 `CountdownEvent_Signal → EnterCriticalSection`에서 막혔고, 실제 디코드(RLGR/DWT/YCbCr)는 ≈20샘플뿐이었다.
- 프로세스 전체 상위 함수: memmove 79, `rfx_rlgr_decode` 57, `rfx_dwt_2d_decode_NEON` 40, `neon_yCbCrToRGB` 36.

**결론 [측정]:** Progressive는 0004 전 yuv.c와 같은 병리를 갖고 있다. 실제 계산보다 잠금 대기와 복사가 크다. 해당 코드는 `vendor/FreeRDP/libfreerdp/codec/progressive.c:1847–1857`이고, RemoteFX도 같은 구조다(`rfx.c:1091–1099`). ClearCodec·Planar·NSC는 스레드 풀을 쓰지 않는다(grep). 이것은 언어 문제가 아니다.

## 2. 후보 영역별 판단

언어 효과와 재작성 기회 효과는 따로 본다. 같은 LLVM 백엔드로 컴파일한 C와 Rust는 같은 알고리즘이면 속도 차이가 보통 ±10 % 안이다 [추정]. 재작성으로 빨라진다면, 그것은 다시 쓰면서 고친 알고리즘·SIMD·복사 제거 덕이다. 그리고 그 작업은 C에서도 할 수 있다.

### 2.1 H.264/HEVC 경로
- (a) 속도: 없음. 디코드는 VideoToolbox 하드웨어가 하고, 후처리(AVC444 결합, YUV→BGRX)는 Metal compute 커널이 한다 [측정 perf.md Milestone 2]. 남은 CPU 비용은 VT 호출, 비트스트림 전달, 복사뿐이다.
- (b) 메모리: 없음.
- (c) 안전성: NAL·SPS 파서(0001 HEVC 패치의 파라미터셋 파싱)만 신뢰할 수 없는 입력이다. 이미 ASan/UBSan과 2×3000 퍼징을 통과했다 [측정 hevc.md].
- **판정: 하지 말 것.** IronRDP도 macOS 하드웨어 디코더가 없어서([§3](#3-이미-있는-rust-rdp-구현)) 오히려 후퇴한다.

### 2.2 소프트웨어 코덱 (ClearCodec, Progressive/RemoteFX, Planar, NSCodec, 색 변환)
- 규모: clear 1910, progressive 2778, rfx 2618 + rlgr 844, planar 1924, nsc 562, color 2084, zgfx 1268행. primitives의 NEON 구현 별도. 합계 ≈14k + primitives 14k행 [측정 wc].
- (a) 속도: 언어 효과 ≈0 [추정]. FreeRDP에는 이미 NEON 경로(`rfx_dwt_2d_decode_NEON`, `neon_yCbCrToRGB…`)가 있다. Rust로 옮기면 그 SIMD를 다시 써야 해서(`std::arch::aarch64` 또는 portable SIMD) 처음에는 느려질 가능성이 크다. 기회 효과(잠금 제거, 복사 제거, 밴드 병렬)는 C로 같은 만큼 얻는다(§5 A).
- (b) 메모리: 없음. 타일 버퍼 크기는 프로토콜이 정한다.
- (c) 안전성: **있음.** 서버 바이트를 길이 필드로 해석하는 디코더라서 FreeRDP CVE가 몰려 온 영역이다. ClearCodec·Planar·NSC·Progressive 관련 경계 검사 CVE가 여러 해 반복됐다 [추정. 이번에 CVE 목록을 조회하지는 않음].
- 비용: 디코더 하나당 FFI 경계가 작다(바이트 슬라이스 입력 → 픽셀 버퍼 출력). 그러나 `gdi/gfx.c`의 `gdi_SurfaceCommand_*` 디스패치를 패치로 바꿔야 하고, 퍼징·비트 일치 검증이 필요하다.
- **판정:** 성능 목적이면 하지 말 것. 보안 강화가 목적이면 ClearCodec 하나로 시제품을 만들 수 있다. Windows가 4096 px 초과 데스크톱에서 실제로 쓰는 코덱이다(winhost/README.md).

### 2.3 H.264 이외 코덱으로 해상도를 더 올리는 문제 (사용자 배경 질문 관련, Rust와 무관)
- HEVC 하드웨어 디코드는 이미 패치 0001에 있다 [측정 hevc.md]. 실기 Windows 11 호스트는 HEVC를 제안하지 않았다 [측정 HANDOFF.md §0].
- 4096 폭 / 36,864 MB 한계는 Windows가 접속 시점에 H.264 사용 여부를 정하는 규칙이다 [측정 HANDOFF.md §0c]. 클라이언트 언어와 무관하다.

### 2.4 프로토콜 코어와 PDU 파싱 (libfreerdp/core ≈108k행, winpr ≈112k행)
- (a) 속도: 없음. 프로브에서 GFX 아닌 스레드는 거의 전부 `poll` 대기였다 [측정, 오늘]. TLS 복호화와 PDU 파싱은 대역폭이 수 Mbit/s 수준이라 무시할 만하다 [추정].
- (b) 메모리: 작음. winpr 추상화(메시지 큐, 이벤트, pollset)의 고정 오버헤드 정도다 [추정, 측정 없음].
- (c) 안전성: 크다. 연결 전 단계(GCC, 라이선스, NLA)는 인증 전 공격 면이다.
- 비용: 이 부분만 떼어 Rust로 바꾸는 것은 사실상 불가능하다. 채널, 코덱, gdi가 모두 `rdpContext`와 `rdpSettings`에 묶여 있다. 할 거라면 IronRDP 전면 이전(§3, §4)이다.

### 2.5 우리 C 파사드 (`Sources/NaruEngine`, ≈6.2k행)
- (a)(b) 없음. 큐는 2048칸 링과 마우스 이동 합치기로 이미 가볍다 [문서 engine.md]. `naru_end_paint`는 사각형 64개까지 스택을 쓴다(`naru_session.c:122`).
- (c) 작음. TSan 0건, `leaks` 0건, 재연결 해머 테스트를 거쳤다 [측정 engine.md "TSan", "Leaks"].
- **판정: 하지 말 것.** 파사드가 존재하는 이유는 FreeRDP C API에 붙는 것이다. Rust로 바꾸면 Swift↔Rust↔C 경계가 둘로 늘어날 뿐이다.

### 2.6 클립보드 형식 변환 (`naru_clip_convert.c` 911행, `naru_clipboard.c` 1412행)
- (a) 속도: 없음. 0.5 s의 대부분은 PNG 인코드/디코드(ImageIO)다 [추정].
- (b) 메모리: 작음. 24 MB DIB 사본 정도이고 256 MB 상한이 있다 [측정 clipboard.md].
- (c) 안전성: **있음.** 원격 DIB 헤더, HTML Format 오프셋, 파일 목록(FILEDESCRIPTORW) 같은 서버 제공 구조를 직접 해석한다. 독립된 순수 함수라서 Rust로 바꾸기 가장 쉽다.
- 비용: 작다. `cdylib`/`staticlib` 하나에 C ABI 함수 몇 개면 된다. 다만 cargo 빌드를 SwiftPM에 넣는 단계(xcframework 하나 더)가 처음 생긴다.
- **판정: Rust 시제품 1순위.** 다만 이득은 안전성뿐이다.

### 2.7 드라이브 / USB / 오디오 채널
- (a)(b) 없음. I/O·장치 한계이고(드라이브 70–125 MB/s, redirection.md), 오디오는 AudioToolbox가 처리한다.
- (c) 중간. rdpdr IRP 파싱과 경로 처리는 서버 입력이다. 0005가 `/` 전체 공유 같은 논리 버그를 고쳤는데, 그런 논리 버그는 Rust로도 막히지 않는다.
- **판정: 낮은 우선순위.** IronRDP의 `ironrdp-rdpdr-native`에 macOS/Linux 파일시스템 백엔드가 있다는 것은 참고할 만하다 [문서](https://github.com/Devolutions/IronRDP/tree/master/crates/ironrdp-rdpdr-native).

### 2.8 Swift 렌더러와 프레임 보간 (Metal/VideoToolbox)
- (a)(b)(c) 없음. 비용은 GPU·ANE 시간과 텍스처 메모리다. Swift도 이미 네이티브 컴파일이고 Metal/VT API는 Swift/ObjC에서 가장 자연스럽다.
- **판정: 하지 말 것.** 이 영역의 메모리는 §5 E, F의 설계 변경으로 줄인다.

### 2.9 연결·보안 (TLS, CredSSP/NLA)
- (a) 없음. NLA+TLS 1.3 접속이 0.13초다 [측정 HANDOFF.md §0].
- (b) 작음. OpenSSL 정적 링크분이 줄 수 있다. 크기는 따로 재지 않았다 [측정 없음].
- (c) 중간. ASN.1/DER, NTLM 파싱은 인증 전 공격 면이다.
- 이전에 나왔던 빌드 문제(`WITH_VERBOSE_WINPR_ASSERT=ON`, Homebrew legacy provider 로드, bench.md 문제 5)는 이미 고쳐져 있다. `scripts/build-freerdp.sh:102` `-DWITH_VERBOSE_WINPR_ASSERT=OFF`, `scripts/build-deps.sh:33–35` `no-module`.
- rustls + sspi-rs로 바꾸는 것은 FreeRDP의 `nla.c`/`tls.c`와 winpr의 sspi·crypto가 OpenSSL에 묶여 있어서 단독 교체가 어렵다. **IronRDP 이전 때만 의미가 있다.**

### 2.10 FFI·빌드 비용 (모든 Rust 시제품 공통) [추정]
- 경계: Swift → (C 헤더) → Rust `extern "C"`. Swift는 Rust를 직접 부르지 못하므로 cbindgen으로 C 헤더를 만들어야 한다. Rust 쪽이 FreeRDP를 불러야 하면 bindgen도 필요하다.
- 빌드: cargo(aarch64/x86_64) → `lipo` → xcframework → SwiftPM `binaryTarget`. 지금 FreeRDP용으로 쓰는 `scripts/build-freerdp.sh` + xcframework 방식과 같은 틀이라 새 개념은 아니다. 그래도 툴체인(rustup)이 하나 늘어난다.
- 바이너리: Rust std를 정적 링크하면 크레이트당 수백 KB~수 MB가 는다. `panic=abort`, LTO, `opt-level="s"`로 줄일 수 있다. 앱이 11 MB라서 체감할 수 있는 크기다.
- 디버깅: lldb로 Rust 심볼을 볼 수 있지만 Swift/C/Rust 혼합 스택에서 Instruments 표시가 덜 친절하다. 패닉이 FFI를 넘으면 안 되므로 경계마다 `catch_unwind` 또는 `panic=abort`가 필요하다.

## 3. 이미 있는 Rust RDP 구현

### IronRDP (Devolutions)
- 라이선스: MIT 또는 Apache-2.0 [문서](https://github.com/Devolutions/IronRDP)
- 버전: `ironrdp` 0.18.0 (2026-12-14), 0.17.0 (2026-07-10). 누적 다운로드 81만 [문서](https://crates.io/api/v1/crates/ironrdp)
- 규모: `crates/` 아래 크레이트 약 100개(egfx, rdpeudp, rdpemt, displaycontrol, cliprdr, rdpdr, rdpsnd, rdpeusb, rdpecam 등). 목록이 잘렸을 수 있음 [문서](https://github.com/Devolutions/IronRDP/tree/master/crates)
- 사용처(README "Who uses IronRDP"): Devolutions Gateway, Cloudflare Access, Teleport, MacRDP 등. 각 제품이 IronRDP를 어느 범위로 쓰는지는 페이지에 없다 [문서](https://github.com/Devolutions/IronRDP)
- 코덱:
  - README가 꼽는 클라이언트 디코드는 RemoteFX. ClearCodec, RemoteFX Progressive, ZGFX는 "library primitive"로 나온다. Planar는 README에 없다 [문서](https://github.com/Devolutions/IronRDP)
  - EGFX 크레이트는 PR #1057로 2026-02-12 병합됐다(AVC420/AVC444 PDU, 서버 송신). 당시 클라이언트는 "Basic DVC processor scaffolding" [문서](https://github.com/Devolutions/IronRDP/pull/1057)
  - 클라이언트 EGFX 연결은 이슈 #1464로 2026-08-30 완료 처리됐다. ClearCodec은 2026-07-30(PR #1175), Progressive는 2026-08-27(PR #1443)에 연결됐다. 이슈는 AVC420과 Uncompressed를 "natively decodes"한다고 쓴다. H.264 디코더 배선이 끝났는지는 페이지에 명확하지 않다 [문서](https://github.com/Devolutions/IronRDP/issues/1464)
  - H.264 디코더 백엔드는 OpenH264(소프트웨어, 기본 꺼짐)와 Windows Media Foundation(`ironrdp-egfx-native`)뿐이다. **"Other platforms currently have no native decoder"**: macOS VideoToolbox는 없다 [문서](https://github.com/Devolutions/IronRDP/tree/master/crates/ironrdp-egfx-native), [문서](https://github.com/Devolutions/IronRDP/tree/master/crates/ironrdp-egfx)
  - AVC444은 디코더가 YUV 평면을 돌려주고 파이프라인이 재결합하는 방식이다 [문서, egfx-native README]. CPU에서 하는지 GPU에서 하는지는 확인하지 못했다.
  - `ironrdp-graphics` README는 "ZGFX, DWT…"만 적고 있다. SIMD 여부는 알 수 없다 [문서](https://github.com/Devolutions/IronRDP/tree/master/crates/ironrdp-graphics)
- NLA/CredSSP: NTLM과 Kerberos를 지원한다(sspi-rs) [문서](https://github.com/Devolutions/IronRDP). sspi-rs는 MIT/Apache, NTLM이 가장 완성돼 있고, Kerberos 일부 경로는 "remains unverified" [문서](https://github.com/Devolutions/sspi-rs)
- TLS: `ironrdp-tls`에서 rustls(aws-lc-rs 또는 ring) 또는 native-tls를 고를 수 있고 기본값은 없다 [문서](https://github.com/Devolutions/IronRDP/tree/master/crates/ironrdp-tls)
- UDP:
  - `ironrdp-rdpeudp`는 MS-RDPEUDP2 데이터 전송을 구현한 sans-I/O 상태 기계다. v1 핸드셰이크, 클라이언트/서버 역할, 성숙도는 README에 없다 [문서](https://github.com/Devolutions/IronRDP/tree/master/crates/ironrdp-rdpeudp)
  - `ironrdp-rdpemt`도 마찬가지로 역할과 통합 상태가 불명확하다 [문서](https://github.com/Devolutions/IronRDP/tree/master/crates/ironrdp-rdpemt)
  - **클라이언트에서 UDP로 그래픽을 받는 것이 실제로 동작하는지는 확인하지 못했다.**
- 동적 해상도: "Display control for dynamic resizing" [문서](https://github.com/Devolutions/IronRDP). 다중 모니터는 README에 언급이 없다(확인 못 함).
- 클립보드: CLIPRDR가 있다. 드라이브는 rdpdr-native의 `nix::backend`(macOS/Linux)가 있다. 스마트카드는 Windows만 지원한다 [문서, 위 URL들]. 오디오는 RDPSND 출력.

**Naru에 대한 의미 [추정]:**
- IronRDP는 2026년에 빠르게 커졌다. EGFX 클라이언트, ClearCodec, Progressive가 올해 여름에 연결됐다.
- 그러나 Naru가 이미 측정까지 끝낸 핵심 세 가지가 없거나 불확실하다.
  1. macOS 하드웨어 H.264/HEVC + Metal 후처리
  2. 검증된 UDP 클라이언트
  3. 우리 패치 0001–0011에 해당하는 것들(드라이브 수정, AAC, 색 메타데이터, cliprdr 다중 인스턴스, urbdrc+libusb)
- 이전하면 VT 디코더와 Metal 경로를 Rust 쪽 `H264Decoder` 트레이트 구현으로 다시 써야 한다. 그 순간 "하드웨어가 하는 일"을 다시 감싸는 것이므로 속도 이득은 없다.
- 이득은 프로토콜 코어 전체의 메모리 안전성 하나다.

### 기타
- 오래된 `rdp-rs`류 외에 유지되는 순수 Rust ClearCodec/Progressive 구현은 찾지 못했다. 검색은 한 번만 했으므로 확인 부족이다.

## 4. 순위

### 프로토타입 가치가 있는 것 (나중에)
1. **클립보드 형식 변환을 Rust로** (안전성). 기대 효과는 서버 제공 DIB/HTML/파일 목록 파싱에서 메모리 오류 부류를 제거하는 것이고, 속도·메모리는 변화 없음.
   - 확인 방법: 같은 입력 말뭉치로 C와 Rust의 출력이 바이트 단위로 같은지, cargo-fuzz 수십억 회에서 크래시 0, 앱 크기 증가(목표 < 1 MB).
2. **ClearCodec 디코더를 Rust로** (안전성, 4096 px 초과 데스크톱의 주 코덱). 기대 효과는 안전성이고 속도는 같거나 약간 느릴 것이다.
   - 확인 방법: 실기 4112×2582 스크롤 콘솔에서 CPU 12–27 %(winhost/README.md)와 비교, 비트 일치, 퍼징.
3. **IronRDP 재평가** (2027년 중반쯤). 조건은 macOS VT 디코더, UDP 클라이언트, 다중 모니터가 갖춰지는 것이다.
   - 확인 방법: naru-probe와 같은 로컬 서버 행렬(bench.md)로 IronRDP 클라이언트의 CPU ms/frame, footprint, 접속 시간을 비교.

### 하지 말 것
- H.264/HEVC 경로, Metal 렌더러, 프레임 보간, C 파사드, 오디오·USB의 Rust 재작성.
- 성능 목적의 코덱 재작성. 같은 효과를 C로 더 싸게 얻는다.
- FreeRDP 코어 부분 교체. 결합도 때문에 불가능에 가깝다.

### "Rust가 개선할 수 있는 영역이 얼마나 되나" [추정]
- 코드 기준: FreeRDP 중 실제로 쓰는 부분은 ≈330k행(core 108k, winpr 112k, codec 47k, primitives 14k, crypto 11k, gdi 9k, 채널 ≈30k)이다. 이 가운데 **CPU 핫 경로이면서 하드웨어/GPU에 묶이지 않은 코드**는 소프트웨어 코덱 + primitives + gdi 복사로 ≈30k행, **10 % 안팎**이다.
- 성능 효과: 그 10 %에서도 언어 교체 자체의 이득은 0~10 %다. 측정된 큰 비용(잠금 경합, 복사)은 언어와 무관하다.
- 메모리 효과: footprint의 대부분(데스크톱 크기 버퍼, VT 캐시, 보간 텍스처)은 언어와 무관하다. **Rust로 줄일 수 있는 메모리는 사실상 없다.**
- 안전성 효과: 서버 바이트를 해석하는 코드 전체(코어 + 코덱 + 채널, 약 2/3)가 대상이다. 이 효과는 크지만 IronRDP 전면 이전 외에는 조금씩만 얻는다.

## 5. Rust 없이 할 수 있는 메모리·성능 개선

| # | 내용 | 근거 | 기대 효과 |
|---|---|---|---|
| A | **Progressive·RemoteFX 타일 작업의 WinPR 스레드 풀을 0004처럼 `dispatch_apply_f`로 교체** (`progressive.c:1847`, `rfx.c:1091`) | [측정, 오늘] 작업자 샘플의 34 %가 `CountdownEvent_Signal` 잠금, GFX 스레드의 23 %가 제출 잠금. perf.md Milestone 1에서 같은 수정으로 AVC444 42.9 → 5.6 ms/frame | Progressive/RFX의 지연과 CPU 감소 [추정. yuv.c 선례가 있어 가능성 높음]. 확인: bench.md progressive/rfx 행 재측정 |
| B | **gdi primary 사본 제거**: GFX surface → primary 복사(`gdi_OutputUpdate`, `gfx.c:214`) 후 다시 렌더러 슬롯으로 memcpy하는 이중 복사. 렌더러가 surface에서 직접 받거나, primary 자체를 IOSurface로 할당 | [코드 확인] `naru_end_paint` → `RDPSession.onFrame` → `MetalRenderer.upload` memcpy (`MetalRenderer.swift:1071`) | 데스크톱 1장 분량 메모리(1080p 8 MB, 4K 33 MB, 7680×4742 146 MB)와 프레임당 0.4–1.8 ms 복사 [추정] |
| C | **H.264 GPU 경로의 진짜 제로 카피**: Metal 커널이 BGRX를 gdi surface에 쓰고, 그것을 CPU가 다시 primary와 슬롯으로 복사한다. 커널 출력을 렌더러 텍스처로 바로 내면 CPU 복사 2회가 사라진다 | [측정] perf.md: 4K 렌더러 upload 1.78 ms, 디코드 wall이 처리 한계를 정함 | 4K AVC444 처리 한계 66 fps의 여유 증가 [추정]. 확인: perf.md capacity 표 재측정 |
| D | **이중 버퍼 따라잡기 복사**: 바뀐 픽셀이 back에 한 번, 다음 프레임에 다른 버퍼에 또 한 번 복사된다(`stale` 목록) | [코드 확인] `MetalRenderer.swift:1067` | 프로토콜 스레드 복사량 절반. GPU blit으로 옮기거나 단일 버퍼 + GPU 복사 [추정] |
| E | **보간 출력을 base + overlay 구조로** (전체 크기 출력 텍스처 대신 R 크기) | [측정] interpolation.md §5: 4K +240…410 MB, 문서에 설계 제안 있음 | 보간 메모리 대부분 [문서상 추정] |
| F | **VT 보간 세션 캐시 상한 축소·유휴 해제** (지금 크기 ≤4개, +~120 MB 상주) | [측정] interpolation.md §7, multimon.md (937행) | 보간 끈 뒤 ~120 MB 회수 [추정] |
| G | **리사이즈 대기 중 슬롯 2장 추가 할당** 줄이기 (대기 desktop은 단일 버퍼로) | [측정] multimon.md (864행): 최대 4×146 MB | 리사이즈 순간 피크 감소 [추정] |
| H | **다중 모니터 union 크기 gdi primary의 빈 영역** (7680×4742 = 36.4 Mpx 중 실제 모니터 27.2 Mpx) | [측정] multimon.md (399행) | 빈 영역 ≈37 MB. B와 함께 per-monitor surface로 가면 사라짐 [추정] |
| I | **디코드 → 업로드 파이프라이닝**: 지금은 한 프로토콜 스레드에서 직렬 | [측정] perf.md capacity는 "serial on the protocol thread" | 처리 한계 fps 상승 [추정] |
| J | ClearCodec 병렬화·SIMD | [측정] 12–27 %로 이미 낮음 | 낮은 우선순위 |
| K | 이미 해결됨: verbose assert 끔, OpenSSL `no-module` | `scripts/build-freerdp.sh:102`, `scripts/build-deps.sh:33` | — |

## 6. 알아내지 못한 것
- 프로토콜, TLS, ZGFX, 네트워크 스택의 CPU를 따로 잰 값이 없다. H.264 end-to-end와 decbench의 차이로만 묶여 있다.
- 앱의 메모리를 구성 요소별로(엔진, AppKit, Metal 드라이버, 픽셀 버퍼) 나눈 측정이 없다. `footprint --by-tag`나 `vmmap`으로 할 수 있다.
- IronRDP:
  - 클라이언트가 실제로 H.264 프레임을 그리는지(배선 완료 여부)
  - AVC444 재결합을 어디서 하는지
  - UDP 클라이언트가 동작하는지
  - 다중 모니터 지원
  - 코덱 SIMD 여부
  - 대형 macOS 제품에서의 클라이언트 사용 사례
- OpenSSL을 rustls로 바꿀 때의 바이너리 크기 차이.
- 오늘 측정은 디버그 Swift 프로브, 720p, 로컬 셰도 서버 기준이다. 실기 Windows Progressive 프레임 비용은 재지 않았다.

## 7. 오케스트레이터 대조 메모 (2026-12-17)
- §5-A 의 표본 수치와 코드 위치는 `prog.sample`, `progressive.c:1847`, `rfx.c:1091` 에서 확인했다.
- IronRDP `ironrdp-egfx-native` 원문에는 H.264 디코더가 Windows Media Foundation 하나만 적혀 있고 "Other platforms currently have no native decoder" 라고 되어 있다. OpenH264 디코더와 버전 0.18.0(2026-12-14)은 원문에서 확인하지 못했다. 결론(맥용 하드웨어 디코더 없음)은 그대로다.
