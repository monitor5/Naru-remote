import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia

func fourcc(_ v: UInt32) -> String { String(bytes: [24,16,8,0].map{ UInt8((v >> $0) & 0xff) }, encoding: .ascii) ?? "\(v)" }

if #available(macOS 26.0, *) {
  typealias C = VTLowLatencyFrameInterpolationConfiguration
  print("isSupported", C.isSupported)
  print("maxDims", String(describing: C.maximumDimensions), "minDims", String(describing: C.minimumDimensions))
  if #available(macOS 27.0, *) {
    for s in [1,2] { print("scale", s, "maxDim", String(describing: C.maximumDimension(forSpatialScaleFactor: s)), "maxPix", String(describing: C.maximumPixelCount(forSpatialScaleFactor: s))) }
  }
  for n in [1,2,3,4] {
    if let c = C(frameWidth: 1920, frameHeight: 1080, numberOfInterpolatedFrames: n) {
      print("n=\(n) ok formats", c.supportedPixelFormats.map(fourcc), "prev", String(describing: c.previousFrameCount), "next", String(describing: c.nextFrameCount))
      if n == 1 { print("srcAttrs", c.sourcePixelBufferAttributes); print("dstAttrs", c.destinationPixelBufferAttributes) }
    } else { print("n=\(n) nil") }
  }
  for (w,h) in [(64,64),(128,96),(1280,720),(1920,1080),(2560,1440),(2560,1600),(3024,1964),(3840,2160),(5120,2880),(1000,333),(1921,1081)] {
    print("cfg \(w)x\(h):", C(frameWidth: w, frameHeight: h, numberOfInterpolatedFrames: 1) != nil)
  }
} else { print("macOS < 26") }
