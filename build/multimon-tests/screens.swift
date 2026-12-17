import AppKit
import CoreGraphics
for s in NSScreen.screens {
  let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! CGDirectDisplayID
  let uuid = CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String } ?? "?"
  let mode = CGDisplayCopyDisplayMode(id)
  let mm = CGDisplayScreenSize(id)
  print("id=\(id) name=\(s.localizedName) frame=\(s.frame) visible=\(s.visibleFrame) scale=\(s.backingScaleFactor) maxFPS=\(s.maximumFramesPerSecond) safe=\(s.safeAreaInsets) aux=\(String(describing: s.auxiliaryTopLeftArea)) builtin=\(CGDisplayIsBuiltin(id)) main=\(CGDisplayIsMain(id)) mode=\(mode?.width ?? 0)x\(mode?.height ?? 0) px=\(mode?.pixelWidth ?? 0)x\(mode?.pixelHeight ?? 0) hz=\(mode?.refreshRate ?? 0) rot=\(CGDisplayRotation(id)) mm=\(mm) edr=\(s.maximumPotentialExtendedDynamicRangeColorComponentValue) uuid=\(uuid) cgbounds=\(CGDisplayBounds(id))")
}
print("separateSpaces=\(NSScreen.screensHaveSeparateSpaces)")
