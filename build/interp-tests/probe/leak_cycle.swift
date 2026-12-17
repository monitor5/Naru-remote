import Foundation
import VideoToolbox
func fp() -> Double { var info = task_vm_info_data_t(); var c = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
  _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(c)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &c) } }; return Double(info.phys_footprint)/1048576 }
func buf(_ w: Int, _ h: Int) -> CVPixelBuffer { var pb: CVPixelBuffer?; CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pb); return pb! }
let n = Int(CommandLine.arguments[1])!, doProcess = CommandLine.arguments[2] == "1"
let W = Int(CommandLine.arguments[3])!, H = Int(CommandLine.arguments[4])!
if #available(macOS 26.0, *) {
  var m0 = 0.0
  for i in 0..<n {
    autoreleasepool {
      let p = VTFrameProcessor()
      try! p.startSession(configuration: VTLowLatencyFrameInterpolationConfiguration(frameWidth: W, frameHeight: H, numberOfInterpolatedFrames: 3)!)
      let a = buf(W,H), b = buf(W,H), d = buf(W,H)
      if doProcess {
        let s = DispatchSemaphore(value: 0)
        let prm = VTLowLatencyFrameInterpolationParameters(sourceFrame: VTFrameProcessorFrame(buffer: b, presentationTimeStamp: CMTime(value: 2, timescale: 1))!, previousFrame: VTFrameProcessorFrame(buffer: a, presentationTimeStamp: CMTime(value: 0, timescale: 1))!, interpolationPhase: [0.5], destinationFrames: [VTFrameProcessorFrame(buffer: d, presentationTimeStamp: CMTime(value: 1, timescale: 1))!])!
        p.process(parameters: prm) { _, _ in s.signal() }; s.wait()
      }
      p.endSession()
      if CommandLine.arguments.count > 5 { for _ in 0..<3 { let s = DispatchSemaphore(value: 0); let prm = VTLowLatencyFrameInterpolationParameters(sourceFrame: VTFrameProcessorFrame(buffer: buf(W,H), presentationTimeStamp: CMTime(value: 2, timescale: 1))!, previousFrame: VTFrameProcessorFrame(buffer: buf(W,H), presentationTimeStamp: CMTime(value: 0, timescale: 1))!, interpolationPhase: [0.5], destinationFrames: [VTFrameProcessorFrame(buffer: buf(W,H), presentationTimeStamp: CMTime(value: 1, timescale: 1))!])!; _ = s; _ = prm } }
    }
    if i == 4 { m0 = fp() }
  }
  sleep(2)
  print(String(format: "%d start/end cycles (process=%@): footprint after 5: %.0f MB, after %d: %.0f MB → %.2f MB/cycle", n, doProcess ? "yes" : "no", m0, n, fp(), (fp()-m0)/Double(n-5)))
}
