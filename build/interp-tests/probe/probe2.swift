import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia

@available(macOS 26.0, *)
func makeBuf(_ w: Int, _ h: Int, fill: UInt8) -> CVPixelBuffer {
  var pb: CVPixelBuffer?
  let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
  CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb)
  CVPixelBufferLockBaseAddress(pb!, [])
  for p in 0..<2 { let a = CVPixelBufferGetBaseAddressOfPlane(pb!, p)!; memset(a, Int32(p==0 ? fill : 128), CVPixelBufferGetBytesPerRowOfPlane(pb!, p)*CVPixelBufferGetHeightOfPlane(pb!, p)) }
  CVPixelBufferUnlockBaseAddress(pb!, [])
  return pb!
}

@available(macOS 26.0, *)
func run(_ w: Int, _ h: Int, n: Int, phases: [Float], iters: Int = 20) async {
  guard let c = VTLowLatencyFrameInterpolationConfiguration(frameWidth: w, frameHeight: h, numberOfInterpolatedFrames: n) else { print("\(w)x\(h) n=\(n): config nil"); return }
  let p = VTFrameProcessor()
  let t0 = Date()
  do { try p.startSession(configuration: c) } catch { print("\(w)x\(h) n=\(n): startSession error \(error)"); return }
  let startMs = Date().timeIntervalSince(t0)*1000
  let a = makeBuf(w,h,fill:40), b = makeBuf(w,h,fill:200)
  var times: [Double] = []
  var err: Error?
  for i in 0..<iters {
    let dst = phases.map { _ in VTFrameProcessorFrame(buffer: makeBuf(w,h,fill:0), presentationTimeStamp: CMTime(value: Int64(i*2+1), timescale: 60))! }
    let src = VTFrameProcessorFrame(buffer: i % 2 == 0 ? b : a, presentationTimeStamp: CMTime(value: Int64(i*2+2), timescale: 60))!
    let prev = VTFrameProcessorFrame(buffer: i % 2 == 0 ? a : b, presentationTimeStamp: CMTime(value: Int64(i*2), timescale: 60))!
    guard let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: src, previousFrame: prev, interpolationPhase: phases, destinationFrames: dst) else { print("\(w)x\(h) n=\(n) phases \(phases): params nil"); p.endSession(); return }
    let s = Date()
    do {
      try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
        p.process(parameters: params) { _, e in if let e { k.resume(throwing: e) } else { k.resume() } }
      }
    } catch { err = error; break }
    times.append(Date().timeIntervalSince(s)*1000); if let z = ProcessInfo.processInfo.environment["PACE_MS"] { usleep(useconds_t(Double(z)! * 1000)) }
    if i == iters-1 {
      let d = dst[0].buffer; CVPixelBufferLockBaseAddress(d, .readOnly); let y = CVPixelBufferGetBaseAddressOfPlane(d,0)!.load(fromByteOffset: (h/2)*CVPixelBufferGetBytesPerRowOfPlane(d,0)+w/2, as: UInt8.self); CVPixelBufferUnlockBaseAddress(d, .readOnly)
      print("   out center Y=\(y)")
    }
  }
  p.endSession()
  if let err { print("\(w)x\(h) n=\(n) phases \(phases): process error \(err)"); return }
  let st = times.dropFirst(3).sorted()
  print(String(format: "%dx%d n=%d phases=%@ start=%.0fms first=%.1fms median=%.2fms p90=%.2fms", w, h, n, phases.description, startMs, times[0], st[st.count/2], st[Int(Double(st.count)*0.9)]))
}

if #available(macOS 26.0, *) {
  let a = CommandLine.arguments
  let w = Int(a[1])!, h = Int(a[2])!, n = Int(a[3])!
  let ph = a[4].split(separator: ",").map{ Float($0)! }
  let sema = DispatchSemaphore(value: 0)
  Task { await run(w,h,n:n,phases:ph, iters: 12); sema.signal() }
  sema.wait()
}
