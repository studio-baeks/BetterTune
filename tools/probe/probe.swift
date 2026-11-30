import CoreAudio
import Foundation
func addr(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress { AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain) }
func u32(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? { var a = addr(s, scope); var v: UInt32 = 0; var sz = UInt32(4); return AudioObjectGetPropertyData(id, &a, 0, nil, &sz, &v) == noErr ? v : nil }
func str(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> String { var a = addr(s); var v: Unmanaged<CFString>?; var sz = UInt32(8); if AudioObjectGetPropertyData(id, &a, 0, nil, &sz, &v) == noErr, let v { return v.takeRetainedValue() as String }; return "?" }
func ids(_ id: AudioObjectID, _ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] { var a = addr(s, scope); var sz: UInt32 = 0; guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &sz) == noErr else { return [] }; var arr = [AudioObjectID](repeating: 0, count: Int(sz)/4); AudioObjectGetPropertyData(id, &a, 0, nil, &sz, &arr); return arr }
func fourcc(_ v: UInt32) -> String { String(bytes: [24,16,8,0].map { UInt8((v >> UInt32($0)) & 0xff) }, encoding: .ascii) ?? "\(v)" }
for d in ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) {
  let outStreams = ids(d, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
  print("== \(str(d, kAudioObjectPropertyName)) uid=\(str(d, kAudioDevicePropertyDeviceUID)) transport=\(fourcc(u32(d, kAudioDevicePropertyTransportType) ?? 0)) outStreams=\(outStreams.count)")
  var a = addr(kAudioDevicePropertyNominalSampleRate); var r: Float64 = 0; var sz = UInt32(8); AudioObjectGetPropertyData(d, &a, 0, nil, &sz, &r)
  print("   rate=\(r) bufFrames=\(u32(d, kAudioDevicePropertyBufferFrameSize) ?? 0) devLatOut=\(u32(d, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput) ?? 0) safetyOut=\(u32(d, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput) ?? 0) devLatIn=\(u32(d, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput) ?? 0) safetyIn=\(u32(d, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeInput) ?? 0)")
  for s in outStreams { print("   outStream latency=\(u32(s, kAudioStreamPropertyLatency) ?? 0)") }
  for s in ids(d, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput) { print("   inStream latency=\(u32(s, kAudioStreamPropertyLatency) ?? 0)") }
  if let ds = u32(d, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput) { print("   dataSource(out)=\(fourcc(ds))") }
  print("   hog=\(u32(d, kAudioDevicePropertyHogMode) ?? 0xFFFF) isRunningSomewhere=\(u32(d, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 9)")
}
