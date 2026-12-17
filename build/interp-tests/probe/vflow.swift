import Foundation
import Vision
import CoreVideo
func buf(_ w: Int, _ h: Int, _ seed: Int) -> CVPixelBuffer {
  var pb: CVPixelBuffer?; CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pb)
  CVPixelBufferLockBaseAddress(pb!, []); let p = CVPixelBufferGetBaseAddress(pb!)!.assumingMemoryBound(to: UInt8.self); let rb = CVPixelBufferGetBytesPerRow(pb!)
  for y in 0..<h { for x in 0..<w { let v = UInt8(((x + seed) / 8 + y / 8) % 2 * 200 + 20); p[y*rb+x*4] = v; p[y*rb+x*4+1] = v; p[y*rb+x*4+2] = v } }
  CVPixelBufferUnlockBaseAddress(pb!, []); return pb!
}
for (w,h) in [(640,360),(1280,720),(1920,1080)] {
  for acc in [VNGenerateOpticalFlowRequest.ComputationAccuracy.low, .medium, .high] {
    let a = buf(w,h,0), b = buf(w,h,6); var ts: [Double] = []
    for _ in 0..<8 {
      let r = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: b, options: [:]); r.computationAccuracy = acc; r.outputPixelFormat = kCVPixelFormatType_TwoComponent16Half
      let s = Date(); try! VNImageRequestHandler(cvPixelBuffer: a, options: [:]).perform([r]); ts.append(Date().timeIntervalSince(s)*1000)
    }
    let st = ts.dropFirst(2).sorted(); print("\(w)x\(h) acc=\(acc.rawValue) median=\(String(format: "%.1f", st[st.count/2]))ms")
  }
}
