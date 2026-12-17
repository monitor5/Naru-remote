# Naru (나루) — macOS RDP 클라이언트

Windows App을 대체하는 네이티브 Mac RDP 클라이언트. Swift/AppKit/Metal → C 파사드(`Sources/NaruRDP`) → 자체 패치를 얹은 FreeRDP 3.34.2(정적 `Frameworks/FreeRDP.xcframework`).

**작업을 이어받으면 먼저 `build/handoff/HANDOFF.md`의 "여기부터" 절을 읽는다.** 워크스트림별 상세는 같은 폴더의 개별 노트에 있다.

## 사용자가 정한 것

- 응답은 한국어.
- 오케스트레이터 방식: 조사 먼저, 하위 에이전트를 적극 병행하고(하위 에이전트는 `model: "opus"`), 결과는 직접 검증한다.
- 우선순위: **끊기지 않고 버벅이지 않는 것**이 글자 선명도보다 먼저다. 안정적이고 가벼워야 하며, 나쁜 회선에서도 쓸 수 있어야 한다.
- 코덱은 H.264에 더해 H.265(HEVC)와 AV1까지 대응하는 것이 목표.
- 색은 정확하게: HDR이 없는 프로토콜에서는 정확한 SDR. SDR을 HDR로 부풀리지 않는다.
- 프레임 보간은 Apple VideoToolbox 저지연 보간만 쓴다(LSFG/DLSS 파생물 금지).

## 지켜야 할 규칙

- `vendor/FreeRDP`는 원본 그대로 둔다. 엔진 변경은 `patches/NNNN-*.patch`로 만들고 `scripts/build-freerdp.sh`로 빌드한다.
- Homebrew 패키지 추가 설치, sudo 금지(cmake·ninja만 설치돼 있음). 의존성은 `scripts/build-deps.sh`가 소스에서 빌드한다.
- git 저장소다(2026-12-17부터, GitHub 비공개 `Naru-remote`, 릴리스 `v1.0.0`). 커밋·푸시·릴리스는 사용자가 요청할 때만. `build/winhost/winhost.env` 등 접속 정보는 절대 올리지 않는다(`.gitignore`가 막고 있다).
- **실제 Windows 호스트**(`build/winhost/`)는 사용자가 실제로 쓰는 데스크톱이다. `build/winhost/README.md`의 규칙을 따른다:
  - 접속 정보는 `build/winhost/winhost.env`에서 읽고, 암호를 대화·보고·로그에 출력하지 않는다.
  - 한 번에 한 세션(`build/winhost/LOCK`). 하위 에이전트는 입력 금지·읽기 전용.
  - 입력은 오케스트레이터만, 자기가 연 창 안에서, Win+R 뒤 화면을 확인하고 나서 보낸다.
  - 레지스트리·정책·재시작 등 호스트 설정 변경과 다중 모니터 접속(창 배치가 바뀜)은 매번 사용자 승인을 받는다.
- USB 리다이렉션 시험은 허가된 SanDisk 3.2Gen1(0781:5595) 한 대만.
- 화면에 창을 띄우는 검증은 작고 어둡게, 포커스를 뺏지 않게, 한 번에 몰아서 한다. 화면이 잠겨 있으면 돌지 않는다(`scripts/screen-locked.sh`).

## 자주 쓰는 명령

```bash
swift build                                   # 앱·프로브 전체 빌드
bash scripts/make-app.sh                      # dist/Naru.app 패키징
scripts/test-gfx-server.sh 35001 --codec avc420 --udp   # 로컬 테스트 서버(패턴 생성)
.build/debug/naru-probe --user test --password test --seconds 8 --trust -- /v:127.0.0.1:35001 /sec:tls /gfx:AVC444:on,AVC420:on /network:auto /multitransport:udp
scripts/onscreen-checks.sh                    # 실제 화면 검증 일괄(잠금 해제 필요, 약 6분)
build/winhost/probe.sh <label> --seconds 3 -- /gfx:AVC444:on /multitransport:udp -clipboard   # 실제 호스트, 읽기 전용
```

`build/`는 대부분 무시되지만 핸드오프 문서(`build/handoff/*.md`), 실제 호스트 도구(`build/winhost`의 스크립트), 테스트 하네스 소스(`build/*-tests`, `build/perf`, `build/liveness`)는 `.gitignore`의 예외 규칙으로 저장소에 들어간다. 새 폴더를 추가하면 예외 규칙도 같이 넣는다. `vendor/`와 `Frameworks/FreeRDP.xcframework`는 저장소에 없고, 엔진 바이너리는 릴리스에 첨부돼 있다.
