# H.264를 넘는 코덱(HEVC/AV1) 정성 평가 (2026-12-17)

범위: 조사와 평가만 했다. 코드, 패치, 호스트 설정은 하나도 바꾸지 않았다. 실제 Windows 호스트에는 접속하지 않았고 `winhost.env`도 읽지 않았다. 아래 근거는 `build/winhost/logs/*.log`(이미 기록된 로그), `vendor/FreeRDP`(3.34.2), 공개 웹 문서뿐이다.

표기:
- **[MS]**: Microsoft 공식 문서
- **[OSS]**: 오픈소스 코드, PR, 이슈. 리버스 엔지니어링·실험 보고 포함. 1차 자료이지만 Microsoft가 보증한 내용은 아니다.
- **[측정]**: 이 프로젝트에서 직접 잰 값
- **[추정]**: 위 근거에서 끌어낸 추론

## 0. 짧은 답

**부분적으로 그렇다.** Windows RDP에는 H.264 다음 코덱으로 **HEVC(H.265)** 가 실제로 있다. 다만 MS-RDPEGFX에는 문서화되지 않은 11.x capability set으로만 오가고, 우리 엔진(패치 0001 + upstream 3.34.2)은 이미 이를 광고하고 디코드할 수 있다. 우리 호스트가 HEVC를 보내지 않은 원인은 클라이언트 쪽이 아니다. **서버가 11.x capset을 아예 고르지 않았기 때문이다(10.7로 확정).** 활성화하려면 사용자 승인이 필요한 레지스트리·정책 변경과, 하드웨어 HEVC 인코더가 있는 GPU가 필요하다. AV1은 Microsoft RDP에 없다(FreeRDP 서버끼리만 쓰는 자체 확장). 해상도 상한(4096 / 36,864 MB)이 HEVC에서 풀리는지는 어디에도 문서화되어 있지 않다. 텍스트 선명도는 HEVC 4:2:0으로 가면 지금의 AVC444v2보다 **나빠진다**.

## 1. 요구사항 표 (우리 호스트에서 HEVC를 받으려면)

| 조건 | 어디 | 현재 상태 | 근거 |
|---|---|---|---|
| 클라이언트가 11.2+ capset에 `HEVC_ENABLE 0x400`, 11.5에 `HEVC_I444 0x2000` 광고 | Naru | **충족**: 11.1/11.2/11.3/11.5 송신, 11.2·11.3은 0x402, 11.5는 0x2402 | [측정] `build/winhost/logs/06-channels.log` 315–318행 |
| 클라이언트 HEVC 디코더 | Naru | **충족**: VideoToolbox HW, 4:2:0·4:4:4 probe 통과 | [측정] 같은 로그 302행, `hevc.md` |
| 서버가 11.x capset을 고르게 하는 스위치 `HKLM\System\CurrentControlSet\Control\Terminal Server\AllowReverseConnectGraphicsCaps = 1` (26H2/26300에서 필요) | 호스트 | **아마 미설정**: 서버가 10.7(0xA0701, flags 0x2)을 확정 | [OSS] FreeRDP #13833, [측정] 06-channels.log 320행 |
| `HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services\HEVCModePreferred = 1` | 호스트 | 모름 | [OSS] #13833 |
| GPU 정책 3종: `bEnumerateHWBeforeSW`, `AVC444ModePreferred`, `AVCHardwareEncodePreferred` (같은 키) | 호스트 | 모름. AVC444v2가 나오므로 일부는 켜져 있을 수 있다 | [MS] Policy CSP ADMX_TerminalServer, [OSS] #13833 |
| 하드웨어 HEVC 인코더가 있는 GPU가 RDP 세션에서 쓰일 것 | 호스트 | 모름 | [MS] AVD GPU 문서, [OSS] #13833 |
| AVD 정책 "Configure H.265/HEVC hardware encoding" (`HEVCHardwareEncodePreferred`) | 호스트 | 필요 없음: 일반 Windows 26H2와 Server 2025에서는 효과가 없었다고 보고됨 | [OSS] #13833 |
| 4:4:4 HEVC | 서버 | **불가**: 공개된 스위치가 없음. 서버 DLL을 패치해야만 나왔다는 보고 | [OSS] #13833, [MS] "falls back to 4:2:0" |

## 2. 프로토콜 (질문 1)

- **[MS]** MS-RDPEGFX 최신판은 **19.0(2026-05-11, Major)** 이다. capset 목록은 여전히 **10.7(0x000A0701)에서 끝나고**, codecId 목록도 AVC444v2(0x000F)에서 끝난다. HEVC, H.265, AV1은 spec 어디에도 없다.
  - https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpegfx/da5c75f9-cd99-450c-98c4-014a496942b0
  - https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpegfx/82e6dd00-914d-4dcc-bd17-985e1268ffb7 (2026-05-08 갱신)
  - https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpegfx/fb919fce-cc97-4d2b-8cf5-a737a00ef1a6
- **[OSS]** 문서에 없는 확장은 FreeRDP 3.34.2(`vendor/FreeRDP/include/freerdp/channels/rdpgfx.h`, `WITH_GFX_AZURE`)에 정리되어 있다.
  - capset: `11.1 0x000B0101`, `11.2 0x000B0200`, `11.3 0x000B0300`, `11.5 0x000B0500`
  - flags: `SCP_DISABLE 0x100`(11.0+), `HEVC_ENABLE 0x400`(11.2+), `AVCMM_ENABLE 0x800`(11.3/11.5), `HEVC_I444 0x2000`(11.5)
  - codecId: `HEVC420 0x0010`, `HEVC444 0x0012`
  - payload(`RDPGFX_HEVC_BITMAP_STREAM`): AVC420과 같은 metablock, `cbNalSizes`(4–2048, 4의 배수)와 NAL 크기 표, 11.5에서는 `frameAttributes` 1바이트(bit0 = key frame), 그 뒤 Annex B NAL. 스트림은 HEVC Main, 4:2:0, full-range BT.709, 재정렬 없음.
  - 출처: 리버스 엔지니어링 보고 https://github.com/FreeRDP/FreeRDP/issues/13833 와 구현 PR https://github.com/FreeRDP/FreeRDP/pull/14144 (2026-11-13 merge), #14151, #14162, #14164
- **[OSS]** IronRDP의 `crates/ironrdp-egfx/PROTOCOL.md`(2026-12-15)는 Windows App 2.0.1747.0 클라이언트를 분석한 문서다.
  - 클라이언트가 보내는 flag 허용치: 11.1 `0x1E2`, 11.2 `0x7E2`, 11.3 `0xFE2`, 11.4(8바이트, display protection 전용) `0x1300`, 11.5 `0x2FE2`
  - 이 외에 `capsSetCount`에 들어가지 않는 **12.1/12.2/12.3 "extended" capset**도 있다(인코더 컨텍스트 GUID와 DRM). 12.x에서는 HEVC가 꺼진 채로 협상된다고 적혀 있다.
  - 이 문서는 MS-RDPEGFX의 product behavior note(3.2.5.19)가 0x000B0101, 0x000B0200, 0x000B0300을 "서버가 echo한다"고만 언급한다고 전한다. 이 주장은 내가 원문에서 직접 확인하지 못했다.
  - https://github.com/Devolutions/IronRDP/blob/master/crates/ironrdp-egfx/PROTOCOL.md
- **[OSS]** AV1/AV2: FreeRDP 자체 확장이다. `RDPGFX_CAPVERSION_FRDP_1 0x00010000`(AV1), `FRDP_2 0x00020000`(AV2, 3.34.0~), codecId `0x0001`. ChangeLog 3.25.0에 "currently works only with FreeRDP based servers"라고 되어 있다. Windows 서버는 이 capset을 모른다.

## 3. 서버 쪽 현황 (질문 2)

- **[MS] AVD / Windows 365 / Dev Box**
  - HEVC 하드웨어 인코딩은 2024-09에 preview, **2025-06에 GA**가 됐다. https://learn.microsoft.com/en-us/azure/virtual-desktop/whats-new-documentation
  - 요구사항(https://learn.microsoft.com/en-us/azure/virtual-desktop/graphics-enable-gpu-acceleration , 2026-11-17 갱신):
    - session host: Windows 10/11, NVIDIA GPU VM(NVv3, NVadsA10 v5, NCasT4_v3. AMD NVv4는 H.264만), GRID 16.2(537.13) 이상
    - desktop app group만(RemoteApp 불가), MMR 비활성
    - AVD admin template 정책 "Configure H.265/HEVC hardware encoding for Remote Desktop Connections"(`terminalserver-avd.admx`) 적용 후 재부팅
  - 원문 인용: 4:4:4로 설정해 두었어도 "the chroma value falls back to 4:2:0 when using HEVC"
  - **클라이언트는 Windows App on Windows 2.0.503.0+ 또는 Remote Desktop app on Windows 1.2.6081+만 지원.** 원문: "Other platforms and versions aren't supported." 즉 macOS의 Windows App은 지원 대상이 아니다.
  - 문서에 적힌 이점은 "25-50% better data compression … at the same video quality"뿐이다. 해상도나 fps 상한은 **언급이 없다**. HEVC는 "full-screen video encoding" 프로필로 동작하며, 원문은 "performs worse than mixed-mode encoding when the screen content is largely text based"라고 한다. https://learn.microsoft.com/en-us/azure/virtual-desktop/graphics-encoding
  - 확인 방법: Connection Information의 "Codecs Used: HEVC", 그리고 이벤트 로그 `RemoteDesktopServices-RdpCoreTs/Operational`(직접 연결)의 Event 162 "HevcProfile", Event 170 "AVC hardware encoder enabled: 1".
- **[OSS] 일반 Windows(AVD 아님)에서도 된다.** #13833 실험 보고 요약:
  - 26H2 26300 + AMD iGPU(Hyper-V GPU-P)에서 11.2로 HEVC420이 왔다. 조건은 `AllowReverseConnectGraphicsCaps=1`과 `HEVCModePreferred=1`. 앞의 값이 없으면 "the server never picks an 11.x version"이라고 한다.
  - Insider 29667은 NVIDIA에서만 됐고 11.5를 골랐다.
  - Server 2025(26100)는 `HEVCModePreferred=1`만으로 11.2를 골랐다. GPU가 없으면 HEVC를 confirm하지 않았다.
  - 26H1(28000)은 11.3을 골랐다.
  - Server 2022는 HEVC를 고른 뒤 첫 프레임에서 세션이 끊겼다.
  - `HEVCHardwareEncodePreferred`(AVD 정책)는 효과가 없었다.
  - **4:4:4는 레지스트리로 켜지지 않는다.** `rdpserverbase.dll`을 패치해야만 0x0012 단일 HEVC RExt 4:4:4 8-bit 스트림이 나왔다(VUI matrix 0).
  - FreeRDP PR #14526(2026-12-09)도 "Windows 11 (26300) over Hyper-V enhanced session … negotiates HEVC420"이라고 보고한다. https://github.com/FreeRDP/FreeRDP/pull/14526
  - 이 내용은 Microsoft 지원 범위 밖이다. 업데이트 한 번에 바뀔 수 있다.
- **AV1**: Microsoft RDP 문서에는 H.264와 HEVC만 있다. AV1 언급은 **찾지 못했다**(부재 확인일 뿐 증명은 아님). AV1 원격 데스크톱은 Citrix HDX(2305~)와 VMware Blast에 있다.
  - https://www.citrix.com/blogs/2023/06/12/maximizing-user-experience-with-advanced-video-codec-support-in-citrix-hdx/
- **서드파티 서버**
  - FreeRDP shadow server: 3.34에서 HEVC(FFmpeg 인코더)와 AV1/AV2를 지원한다 [OSS]. 우리는 테스트 전용 VideoToolbox 인코더로 E2E를 이미 검증했다(`hevc.md`).
  - xrdp, gnome-remote-desktop, KRdp: HEVC 흔적이 없다(H.264만). KRdp는 AVC420만 쓴다는 버그가 있다: https://mail.kde.org/pipermail/unassigned-bugs/2025-April/066894.html
  - IronRDP: 프로토콜 분석 문서뿐이고 HEVC 디코드는 없다. ogon과 Thincast는 확인하지 못했다.

## 4. 클라이언트·패치 비교 (질문 3)

- upstream FreeRDP 3.34(2026-11~12)에 HEVC 클라이언트(capset 광고, 파싱, `gdi_SurfaceCommand_HEVC`)와 서버가 들어왔다. 디코더는 FFmpeg과 Media Foundation뿐이다. **VideoToolbox HEVC는 upstream에 없고, 우리 패치 0001이 그 빈자리를 채운다.** AV1 VideoToolbox(#14220)는 upstream에 있다. M3+ 전용이고 Main(4:2:0)만 지원한다. https://github.com/FreeRDP/FreeRDP/pull/14220
- **패치 0001은 와이어 형식을 하나도 바꾸지 않는다.** capset, flag, payload 파싱은 전부 upstream 코드(`rdpgfx_main.c` 605–660행)이고 0001은 디코드 백엔드만 추가한다. 따라서 Microsoft 서버와의 호환성은 upstream 구현과 같다. upstream 구현은 실제 Windows(26300/29667/26H1/Server 2025)의 덤프로 만들어졌다 [OSS].
- 우리가 보내는 flag(0x402, 0x2402)는 Windows App의 허용 비트 안에 있고 #13833이 동작을 확인한 조합이다 [OSS]. **클라이언트 쪽 변경은 필요 없다고 본다** [추정].
- 남은 차이와 미확인 사항 [추정]:
  - (a) Windows App이 보내는 12.x extended capset은 우리가 보내지 않는다. HEVC에는 필요 없다고 보고되어 있다(12.x는 HEVC off).
  - (b) Windows HEVC 스트림의 실제 형태(AUD, VUI, 다중 slice, `frameAttributes`)는 하네스로 흉내만 냈다. 실제 Windows 출력으로 디코드해 본 적은 없다. #13833에 첨부된 `/dump:record` 파일이 있으니 로컬에서 재생해 보면 확인할 수 있다(아래 6절).
  - (c) `/gfx-hevc` 대신 `/gfx:...,HEVC:on`을 쓴다. `ConnectionArguments.swift`는 이미 `.auto`에 `HEVC:on`을 넣는다.

## 5. 우리 호스트가 HEVC를 안 보낸 이유 (질문 4, 가능성 순)

결정적 관찰 [측정]: 06-channels.log에서 클라이언트는 11.1–11.5를 HEVC flag와 함께 보냈다. 그런데 서버는 `RDPGFX_CAPVERSION_107 [0x000A0701] flags 0x2`를 확정했다. 서버는 HEVC 이전 단계인 capset 선택에서 이미 11.x를 거절한 것이다.

| 순위 | 원인 | 근거 | 읽기 전용 확인 방법 |
|---|---|---|---|
| 1 | `AllowReverseConnectGraphicsCaps` 미설정. 26H2(26300)는 이 값 없이는 11.x를 고르지 않는다 | [OSS] #13833. 우리 빌드도 10.26300이고, 증상(10.7 확정)이 정확히 일치한다 | `reg query "HKLM\System\CurrentControlSet\Control\Terminal Server" /v AllowReverseConnectGraphicsCaps` |
| 2 | `HEVCModePreferred` 미설정. 11.x가 되더라도 이 값이 없으면 0x400을 confirm만 하고 HEVC 프레임은 보내지 않는다 | [OSS] #13833 | `reg query "HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services"` (`HEVCModePreferred`, `bEnumerateHWBeforeSW`, `AVC444ModePreferred`, `AVCHardwareEncodePreferred`, `HEVCHardwareEncodePreferred` 확인) |
| 3 | RDP 세션이 쓸 수 있는 하드웨어 HEVC 인코더가 없음(GPU 종류, 드라이버, 또는 "Use hardware graphics adapters" 정책 꺼짐) | [MS] HEVC는 GPU 필수, [OSS] HW 인코더가 없으면 HEVC 미제공, 같은 AMD라도 빌드에 따라 거부된 사례 | PowerShell `Get-CimInstance Win32_VideoController \| select Name,DriverVersion`. 세션 뒤 이벤트 로그: `wevtutil qe Microsoft-Windows-RemoteDesktopServices-RdpCoreTs/Operational /q:"*[System[(EventID=162 or EventID=170)]]" /c:10 /rd:true /f:text` (170의 "AVC hardware encoder enabled", 162의 프로필 이름) |
| 4 | 기능이 AVD 전용(에디션이나 라이선스) | [MS] 지원 범위는 AVD + Windows 클라이언트. 하지만 [OSS] 일반 Win11 26H2와 Server 2025에서 동작했다는 보고가 있다. "지원되지 않음"이지 "차단됨"은 아닌 것으로 보인다 | 에디션 확인: `reg query "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion" /v EditionID` |
| 5 | 클라이언트 flag 누락이나 오류 | 로그상 0x402/0x2402를 정상 송신했다. 서버가 11.x를 고르지 않았으니 flag 문제일 수 없다 | 이미 확인됨(06-channels.log) |

참고: AVC444v2가 나온다는 것은 `AVC444ModePreferred` 계열이 켜져 있거나 기본 동작이라는 뜻이다. 4:4:4가 기본은 아니라는 점을 생각하면 일부 정책이 이미 켜져 있을 수 있다 [추정].

**시도하려면 필요한 변경 (모두 사용자 승인 필요, 실행하지 않음):**
1. 호스트 레지스트리: `HKLM\System\CurrentControlSet\Control\Terminal Server\AllowReverseConnectGraphicsCaps` = DWORD 1 (문서화되지 않은 값)
2. 호스트 정책 키 `HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services`(로컬 그룹 정책으로 설정하는 편이 낫다): `bEnumerateHWBeforeSW=1`, `AVC444ModePreferred=1`, `AVCHardwareEncodePreferred=1`, `HEVCModePreferred=1`
3. 재부팅(MS 문서는 정책 적용 후 restart를 요구한다). 이것은 사용자 실사용 데스크톱에 대한 시스템 변경이다. 되돌리려면 값을 삭제하고 다시 재부팅해야 한다.
4. 부작용 가능성 [추정]:
   - GPU 렌더링 정책이 사용자의 RDP 세션 동작을 바꿀 수 있다.
   - 11.x를 고른 서버가 이전에 측정한 동작(크기 한계, 라이브 리사이즈 크래시)을 바꿀 수 있다.
   - 하드웨어 인코더가 없으면 아무 변화가 없다.

## 6. 기대 효과 (질문 5)

- **해상도 상한**
  - [추정, 강함] 지금의 H.264 상한 36,864 MB는 **H.264 Level 5.1/5.2의 MaxFS와 같다.** 4096×2304는 위키백과 레벨표에 나오는 Level 5.1/5.2의 최대 예시 해상도다. Windows가 Level 5.2 인코더로 고정되어 있다는 해석이 자연스럽다. https://en.wikipedia.org/wiki/Advanced_Video_Coding (Levels)
  - HEVC Level 5.x의 MaxLumaPs는 8,912,896(4096×2160급)이고 Level 6.x는 35,651,584(8192×4320급)다. https://en.wikipedia.org/wiki/High_Efficiency_Video_Coding_tiers_and_levels
  - 우리 내장 패널 4112×2582는 10.6M 샘플이라 **HEVC Level 5.x로도 넘친다.** Level 6이 필요하다. Windows가 HEVC에 어떤 레벨이나 크기 상한을 거는지는 **어떤 문서에도 없다.** MS 문서의 클라이언트 요구조건도 "4K YUV 4:2:0 decode"뿐이다.
  - NVENC HEVC는 8192 폭까지 지원하지만, Windows가 그만큼 열어 주는지는 모른다 [추정]. https://developer.nvidia.com/video-encode-and-decode-gpu-support-matrix-new
  - **결론: "HEVC면 4096 벽이 풀린다"는 예상은 검증되지 않았다.** 실험 1회(4112×2582 접속)로 확인해야 한다.
- **비트레이트와 화질**: [MS] 같은 화질에서 25–50% 절감. LAN과 Tailscale 환경에서 이미 66–90 fps가 나오므로 체감 이득은 대역폭이 좁을 때 주로 생긴다 [추정].
- **텍스트 선명도: 나빠진다.** [MS] HEVC는 4:2:0 고정이고(4:4:4 설정은 4:2:0으로 떨어진다), full-screen video 프로필은 텍스트에서 mixed-mode보다 못하다고 MS가 직접 쓴다. 지금 호스트는 AVC444v2(4:4:4)다. 색 글자, ClearType 가장자리, 1px 색 선은 HEVC420에서 흐려진다. 우리 하네스에서도 1px chroma 띠가 4:2:0에서 약 10.5 dB로 무너졌다 [측정, `hevc.md`]. HEVC444는 공개 스위치가 없다 [OSS].
- **디코드 비용 (Apple Silicon, [측정] M1 Max, `hevc.md`)**: 1080p HEVC420 1.8 ms, 4K HEVC420 4.8 ms, 4K HEVC444 8.2 ms. 4K AVC444v2 실측 디코드는 약 4–10 ms(`perf.md`, 로그)다. HEVC420은 AVC444(두 스트림을 합성)보다 가볍거나 비슷하다. 지연은 같은 수준이고 재정렬이 없으며 1프레임 단위다 [추정].
- **HDR: 열리지 않는다.** [OSS] Windows가 보내는 스트림은 HEVC Main 8-bit BT.709다. Main10, PQ, HLG를 보내는 Windows 경로는 문서에도 보고에도 없다(`hdr.md` §2와 같은 결론). 패치 0011의 HDR 경로는 그대로 "서버 대기" 상태다.
- **나아지지 않는 것**:
  - ClearCodec/Progressive 세션(4096 초과 접속)의 갱신률. 이것은 HEVC가 레벨 6로 열리지 않는 한 그대로다.
  - 라이브 리사이즈로 크기 한계를 넘을 때의 `ERRINFO_GRAPHICS_SUBSYSTEM_FAILED`
  - 텍스트 품질
  - 서버 측 프레임률(DWM 상한)
  - 서버가 HEVC를 보내지 않는 대다수 환경(macOS 클라이언트는 MS 지원 대상이 아니다)
  - AV1: Windows 서버가 없으므로 이득이 0이다. FreeRDP 서버를 상대로 할 때만 의미가 있고, 그 경우에도 VideoToolbox HW는 M3 이상 4:2:0에서만 동작한다.

## 7. 권고 (질문 6)

- **우선순위는 낮게, 실험은 싸게.** 클라이언트는 이미 준비되어 있어 추가 코드가 거의 필요 없다. 이득은 해상도 상한 해제라는 미확인 가설 하나에 걸려 있고, 대신 텍스트 품질을 잃는다. 기본값은 AVC444v2로 두고, HEVC는 "4096 초과 화면에서 H.264 대신" 쓰는 옵션 후보로만 본다.
- **가장 작은 다음 실험 (호스트 변경 없음, 로컬만)**:
  1. #13833 첨부 덤프(`freerdp-hevc420-dumps.zip`, `freerdp-hevc444-26h1-dumps.zip`)를 받는다. 외부 파일 다운로드이므로 사용자 승인이 필요하다.
  2. 스테이징 엔진으로 `/dump:replay` 재생한다. 실제 Windows HEVC420/444 비트스트림이 VideoToolbox 패치로 깨끗이 디코드되는지 본다(AUD, `frameAttributes`, matrix 0 4:4:4).
  3. naru-probe가 dump replay를 지원하지 않으면 xfreerdp 수준의 작은 하네스가 필요하다.
- **그다음 실험 (사용자 승인 필요)**:
  1. 오케스트레이터가 5절의 `reg query` 몇 개와 GPU 이름 확인을 읽기 전용으로 한다.
  2. HW HEVC 인코더 GPU가 있으면, 사용자 승인 후 레지스트리 2개와 정책을 켜고 재부팅한다.
  3. 1920×1080과 4112×2582로 각각 접속해 codec, capset, fps를 기록한다.
  4. 끝나면 원복한다.
- **차단 요인**:
  - 호스트 GPU와 인코더를 모른다.
  - 사용자 데스크톱 시스템 설정 변경과 재부팅이 필요하다.
  - 의존하는 값이 문서화되지 않았다(`AllowReverseConnectGraphicsCaps`, `HEVCModePreferred`). Windows 업데이트로 바뀔 수 있다.
  - Microsoft는 HEVC를 AVD + Windows 클라이언트 조합에서만 지원한다.
- **사용자에게 불확실하다고 알릴 것**:
  - (1) HEVC가 4096 / 36,864 MB 벽을 실제로 넘는지는 아무도 문서화하지 않았다.
  - (2) 일반 Windows 11에서 동작한다는 근거는 커뮤니티 실험 보고 1건과 PR 1건뿐이다.
  - (3) 실제 Windows HEVC 스트림을 우리 디코더로 디코드해 본 적은 아직 없다.
  - (4) 텍스트는 오히려 나빠질 가능성이 높다.
  - (5) HDR은 이 경로로 열리지 않는다.

## 확인하지 못한 것

- 우리 호스트의 GPU, 레지스트리 값, 이벤트 로그(접근 금지).
- MS-RDPEGFX 19.0 PDF 본문의 변경 목록과 3.2.5.19 product behavior note 원문(IronRDP 문서에서 재인용했을 뿐).
- `HEVCModePreferred`, `AllowReverseConnectGraphicsCaps`의 Microsoft 공식 문서(없음). `HEVCHardwareEncodePreferred`라는 이름도 커뮤니티 보고에서만 확인했다.
- Windows HEVC 인코더의 레벨과 최대 크기, 그리고 다중 모니터에서 모니터별 상한.
- Thincast, ogon의 HEVC 여부.
- macOS Windows App이 HEVC를 받는지 여부. 비교표에 코덱 항목이 없고, 문서상으로는 미지원이다.
