#!/bin/bash
# Prints 0 when the Mac's screen is unlocked, 1 when it is locked or the state cannot be read.
# (The system python has no Quartz module, so this asks CoreGraphics through swift.)
out=$(swift -e 'import CoreGraphics; import Foundation
guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { print(1); exit(0) }
print(((d["CGSSessionScreenIsLocked"] as? Int) ?? 0) != 0 ? 1 : 0)' 2>/dev/null | tail -1)
case "$out" in 0) echo 0 ;; *) echo 1 ;; esac
