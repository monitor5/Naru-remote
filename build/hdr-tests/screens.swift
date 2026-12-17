import AppKit
for (i,s) in NSScreen.screens.enumerated() {
  let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! UInt32
  print(i, s.localizedName, "id", id, "frame", s.frame, "scale", s.backingScaleFactor, "maxfps", s.maximumFramesPerSecond,
        "EDRcur", s.maximumExtendedDynamicRangeColorComponentValue, "EDRpot", s.maximumPotentialExtendedDynamicRangeColorComponentValue,
        "EDRref", s.maximumReferenceExtendedDynamicRangeColorComponentValue, "cs", s.colorSpace?.localizedName ?? "-",
        "builtin", CGDisplayIsBuiltin(id))
}
