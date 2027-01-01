# Naru (나루) — macOS RDP 클라이언트

Windows App을 대체하는 네이티브 Mac RDP 클라이언트. Swift/AppKit/Metal → C 파사드(`Sources/NaruEngine`, 공개 헤더 `include/NaruRDP.h`) → 자체 패치를 얹은 FreeRDP 3.34.2(정적 `Frameworks/FreeRDP.xcframework`).

**작업을 이어받으면 먼저 `docs/handoff/HANDOFF.md`의 "여기부터" 절을 읽는다.** 워크스트림별 상세는 같은 폴더의 개별 노트에 있다.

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
- git 저장소다(2026-12-17부터, GitHub 비공개 `Naru-remote`, 릴리스 `v1.0.0`). 커밋·푸시·릴리스는 사용자가 요청할 때만. `Tools/winhost/winhost.env` 등 접속 정보는 절대 올리지 않는다(`.gitignore`가 막고 있다).
- **실제 Windows 호스트**(`Tools/winhost/`)는 사용자가 실제로 쓰는 데스크톱이다. `Tools/winhost/README.md`의 규칙을 따른다:
  - 접속 정보는 `Tools/winhost/winhost.env`에서 읽고, 암호를 대화·보고·로그에 출력하지 않는다.
  - 한 번에 한 세션(`Tools/winhost/LOCK`). 하위 에이전트는 입력 금지·읽기 전용.
  - 입력은 오케스트레이터만, 자기가 연 창 안에서, Win+R 뒤 화면을 확인하고 나서 보낸다.
  - 레지스트리·정책·재시작 등 호스트 설정 변경과 다중 모니터 접속(창 배치가 바뀜)은 매번 사용자 승인을 받는다.
- USB 리다이렉션 시험은 허가된 SanDisk 3.2Gen1(0781:5595) 한 대만.
- 화면에 창을 띄우는 검증은 작고 어둡게, 포커스를 뺏지 않게, 한 번에 몰아서 한다. 화면이 잠겨 있으면 돌지 않는다(`scripts/screen-locked.sh`).

## 자주 쓰는 명령

```bash
swift build                                   # 앱·프로브 전체 빌드
swift test                                    # 단위 테스트(Tests/: NaruCore·NaruHostTuning·NaruSession·NaruEngine)
scripts/test.sh                               # 빌드+단위 테스트+화면 없는 루프백 묶음(clip·hostsetup·interp·uploadbench·hdr-present), 묶음마다 PASS/FAIL 한 줄
scripts/test.sh --onscreen                    # 위 + 화면 하네스(잠금 해제 필요, 작은 창)
bash scripts/make-app.sh                      # dist/Naru.app 패키징
scripts/test-gfx-server.sh 35001 --codec avc420 --udp   # 로컬 테스트 서버(패턴 생성)
.build/debug/naru-probe --user test --password test --seconds 8 --trust -- /v:127.0.0.1:35001 /sec:tls /gfx:AVC444:on,AVC420:on /network:auto /multitransport:udp
scripts/onscreen-checks.sh                    # 실제 화면 검증 일괄(잠금 해제 필요, 약 6분)
Tools/harness/<이름>/run.sh                   # 하네스 하나만(README.md 한 줄 설명, 포트 35200–35299)
Tools/winhost/probe.sh <label> --seconds 3 -- /gfx:AVC444:on /multitransport:udp -clipboard   # 실제 호스트, 읽기 전용
```

테스트는 두 곳에 있다. 순수 로직은 루트 패키지의 `Tests/<모듈>Tests/`(`@testable import`, 픽스처·골든 파일 포함, C 테스트는 `Tests/NaruEngineTestCases`)이고, 로컬 서버나 화면이 필요한 하네스는 `Tools/harness/<이름>/`(각각 `README.md`와 `run.sh`, 마지막 줄 `PASS|FAIL <이름> …`)다. 빌드 산출물·로그는 모두 `.build*/`(주로 `.build-harness/`)로 가고 무시된다. `build/`는 대부분 무시되며, 남은 `build/*-tests`·`build/perf` 소스는 예전 실험 기록이라 `.gitignore`의 예외 규칙으로만 남아 있다(새 하네스는 `Tools/harness`에 만든다). 핸드오프 문서는 `docs/handoff/*.md`, 실제 호스트 도구는 `Tools/winhost`의 스크립트다. 소스를 옮긴 뒤 하네스 심볼릭 링크가 끊기면 `scripts/dev/relink-harnesses.py`. `vendor/`와 `Frameworks/FreeRDP.xcframework`는 저장소에 없고, 엔진 바이너리는 릴리스에 첨부돼 있다.
