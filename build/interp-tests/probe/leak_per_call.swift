import Foundation
import VideoToolbox
func fp() -> Double { var info = task_vm_info_data_t(); var c = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
  _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(c)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &c) } }; return Double(info.phys_footprint)/1048576 }
func buf(_ w: Int, _ h: Int) -> CVPixelBuffer { var pb: CVPixelBuffer?; CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pb); return pb! }
let W = 1280, H = 720
if #available(macOS 26.0, *) {
  let p = VTFrameProcessor()
  try! p.startSession(configuration: VTLowLatencyFrameInterpolationConfiguration(frameWidth: W, frameHeight: H, numberOfInterpolatedFrames: 3)!)
  var m0 = 0.0
  for i in 0..<300 {
    autoreleasepool {
      let s = DispatchSemaphore(value: 0)
      let prm = VTLowLatencyFrameInterpolationParameters(sourceFrame: VTFrameProcessorFrame(buffer: buf(W,H), presentationTimeStamp: CMTime(value: Int64(2*i+2), timescale: 1))!, previousFrame: VTFrameProcessorFrame(buffer: buf(W,H), presentationTimeStamp: CMTime(value: Int64(2*i), timescale: 1))!, interpolationPhase: [0.5], destinationFrames: [VTFrameProcessorFrame(buffer: buf(W,H), presentationTimeStamp: CMTime(value: Int64(2*i+1), timescale: 1))!])!
      p.process(parameters: prm) { _, _ in s.signal() }; s.wait()
    }
    if i == 9 { m0 = fp() }
  }
  let m1 = fp()
  p.endSession()
  sleep(1)
  print(String(format: "one session, 300 process calls with fresh buffers: %.0f MB after 10, %.0f MB after 300 (%.3f MB/call), %.0f MB after endSession", m0, m1, (m1-m0)/290, fp()))
}
