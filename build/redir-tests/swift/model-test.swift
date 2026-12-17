import Foundation
var fails = 0
func check(_ c: Bool, _ m: String) { print((c ? "PASS " : "FAIL ") + m); if !c { fails += 1 } }
let S = "/private/tmp/claude-501/s/040464070820/scratchpad/redir"
check(ConnectionArguments.sanitizedDriveName("문서") == "", "korean-only -> empty")
check(ConnectionArguments.sanitizedDriveName("My Share") == "My_Share", "space -> _")
check(ConnectionArguments.sanitizedDriveName("a:b<c>|d") == "a_b_c_d", "symbols")
check(ConnectionArguments.sanitizedDriveName("프로젝트 2026 docs") == "2026_docs", "mixed")
check(ConnectionArguments.sanitizedDriveName(String(repeating: "x", count: 40)).count == 32, "max 32")
var r = RedirectionSettings()
r.folders = [SharedFolder(name: "Docs", path: S + "/t/sw/문서"), SharedFolder(name: "docs", path: S + "/t/sw"),
             SharedFolder(name: "문서", path: S + "/t/sw/문서"), SharedFolder(name: "c", path: S + "/t/sw/co,mma"),
             SharedFolder(name: "gone", path: "/nonexistent/x"), SharedFolder(name: "f", path: S + "/t/sw/file.txt"),
             SharedFolder(name: "q", path: S + "/t/sw/a\"b")]
let names = ConnectionArguments.driveNames(for: r.folders)
print(names)
check(names[0] == "Docs" && names[1] == "docs_2" && names[2] == "Mac", "unique + fallback")
var p = ConnectionProfile(); p.redirection = r
let args = ConnectionArguments.build(for: p).filter { $0.hasPrefix("/drive") }
print(args)
check(args.count == 4, "4 drive args (3 valid + none for bad)")
check(args.contains("/drive:c,\"" + S + "/t/sw/co,mma\""), "comma quoted")
let probs = ConnectionArguments.unavailableSharedFolders(in: r).map { $0.1 }
check(probs == [.missing, .notAFolder, .unsupportedPath], "problems \(probs)")
r.externalDrives = true; p.redirection = r
check(ConnectionArguments.build(for: p).contains("/drive:hotplug,*"), "external drives arg")
// decoding tolerance: old JSON without new keys / without folder ids
let old = "{\"clipboard\":false,\"folders\":[{\"name\":\"A\",\"path\":\"/tmp\"},{\"bad\":1}]}".data(using: .utf8)!
let d = try! JSONDecoder().decode(RedirectionSettings.self, from: old)
check(d.clipboard == false && d.folders.count == 1 && d.externalDrives == false && d.audioOutput == .local, "tolerant decode")
let rt = try! JSONDecoder().decode(RedirectionSettings.self, from: try! JSONEncoder().encode(r))
check(rt == r, "roundtrip")
print(fails == 0 ? "ALL PASS" : "FAILURES \(fails)")
