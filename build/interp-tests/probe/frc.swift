import Foundation
import VideoToolbox
import CoreMedia
func fourcc(_ v: UInt32) -> String { String(bytes: [24,16,8,0].map{ UInt8((v >> $0) & 0xff) }, encoding: .ascii)! }
func makeBuf(_ w: Int, _ h: Int, _ f: OSType) -> CVPixelBuffer { var pb: CVPixelBuffer?; CVPixelBufferCreate(nil, w, h, f, [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pb); return pb! }
let w = Int(CommandLine.arguments[1])!, h = Int(CommandLine.arguments[2])!
guard let c = VTFrameRateConversionConfiguration(frameWidth: w, frameHeight: h, usePrecomputedFlow: false, qualityPrioritization: .normal, revision: VTFrameRateConversionConfiguration.defaultRevision) else { print("nil"); exit(0) }
print("FRC supported", VTFrameRateConversionConfiguration.isSupported, "formats", c.supportedPixelFormats.map(fourcc), "max", String(describing: VTFrameRateConversionConfiguration.maximumDimensions))
let f = c.supportedPixelFormats[0]
let p = VTFrameProcessor(); let t0 = Date(); try! p.startSession(configuration: c); print("start ms", Int(Date().timeIntervalSince(t0)*1000))
let a = makeBuf(w,h,f), b = makeBuf(w,h,f); var ts: [Double] = []
let sema = DispatchSemaphore(value: 0)
for i in 0..<12 {
  let d = VTFrameProcessorFrame(buffer: makeBuf(w,h,f), presentationTimeStamp: CMTime(value: Int64(2*i+1), timescale: 60))!
  let prm = VTFrameRateConversionParameters(sourceFrame: VTFrameProcessorFrame(buffer: a, presentationTimeStamp: CMTime(value: Int64(2*i), timescale: 60))!, nextFrame: VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: Int64(2*i+2), timescale: 60))!, opticalFlow: nil, interpolationPhase: [0.5], submissionMode: .sequential, destinationFrames: [d])!
  let s = Date(); var err: Error?
  p.process(parameters: prm) { _, e in err = e; sema.signal() }; sema.wait()
  if let err { print("err", err); break }
  ts.append(Date().timeIntervalSince(s)*1000)
}
p.endSession(); let st = ts.dropFirst(2).sorted(); if !st.isEmpty { print("\(w)x\(h) FRC median \(String(format: "%.1f", st[st.count/2]))ms") }
