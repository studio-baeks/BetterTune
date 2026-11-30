import CoreAudio
import AudioToolbox
import Foundation
var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
func ms(_ a: UInt64, _ b: UInt64) -> Double { Double(b - a) * Double(tb.numer)/Double(tb.denom)/1e6 }
func addr(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress { AudioObjectPropertyAddress(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain) }
func defaultOut() -> String { var a = addr(kAudioHardwarePropertyDefaultOutputDevice); var d = AudioObjectID(0); var sz = UInt32(4); AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz, &d); var ua = addr(kAudioDevicePropertyDeviceUID); var s: Unmanaged<CFString>?; sz = 8; AudioObjectGetPropertyData(d, &ua, 0, nil, &sz, &s); return s!.takeRetainedValue() as String }
final class S { var first: UInt64 = 0; var calls = 0; var cpuNs: UInt64 = 0 }
let uid = defaultOut()
for n in [1, 4, 8, 16] {
  let t0 = mach_absolute_time()
  var tapIDs: [AudioObjectID] = []; var descs: [CATapDescription] = []
  for i in 0..<n { let t = CATapDescription(stereoGlobalTapButExcludeProcesses: []); t.uuid = UUID(); t.muteBehavior = .unmuted; t.isPrivate = true; t.name = "b\(i)"; var id = AudioObjectID(0); AudioHardwareCreateProcessTap(t, &id); tapIDs.append(id); descs.append(t) }
  let t1 = mach_absolute_time()
  let desc: [String: Any] = [kAudioAggregateDeviceNameKey: "BetterTune-probe3", kAudioAggregateDeviceUIDKey: UUID().uuidString, kAudioAggregateDeviceMainSubDeviceKey: uid, kAudioAggregateDeviceClockDeviceKey: uid, kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]], kAudioAggregateDeviceTapListKey: descs.map { [kAudioSubTapUIDKey: $0.uuid.uuidString, kAudioSubTapDriftCompensationKey: true] }]
  var agg = AudioObjectID(0); AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg)
  let t2 = mach_absolute_time()
  let st = S(); var proc: AudioDeviceIOProcID?
  AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, inD, _, outD, _ in
    let a = mach_absolute_time(); if st.first == 0 { st.first = a }; st.calls += 1
    for b in UnsafeMutableAudioBufferListPointer(outD) { if let q = b.mData { memset(q, 0, Int(b.mDataByteSize)) } }
    st.cpuNs += mach_absolute_time() - a
  }
  let t3 = mach_absolute_time()
  AudioDeviceStart(agg, proc)
  let t4 = mach_absolute_time()
  while st.first == 0 && ms(t4, mach_absolute_time()) < 2000 { usleep(500) }
  let t5 = st.first
  usleep(700_000)
  var ia = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput, mElement: 0); var sz = UInt32(0); AudioObjectGetPropertyDataSize(agg, &ia, 0, nil, &sz)
  print("N=\(n): createTaps \(String(format:"%.1f", ms(t0,t1)))ms createAgg \(String(format:"%.1f", ms(t1,t2)))ms createIOProc \(String(format:"%.1f", ms(t2,t3)))ms start() \(String(format:"%.1f", ms(t3,t4)))ms firstCallbackAfterStart \(String(format:"%.1f", ms(t4,t5)))ms inStreams=\(sz/4) calls/700ms=\(st.calls)")
  let t6 = mach_absolute_time()
  AudioDeviceStop(agg, proc); AudioDeviceDestroyIOProcID(agg, proc!); AudioHardwareDestroyAggregateDevice(agg); for t in tapIDs { AudioHardwareDestroyProcessTap(t) }
  print("   teardown \(String(format:"%.1f", ms(t6, mach_absolute_time())))ms")
}
