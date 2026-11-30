import CoreAudio
import AudioToolbox
import Foundation

func addr(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress { AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain) }
func settable(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> String {
  var a = addr(s); var b = DarwinBoolean(false)
  let e = AudioObjectIsPropertySettable(id, &a, &b); return e == noErr ? "\(b.boolValue)" : "err\(e)"
}
func defaultOut() -> String {
  var a = addr(kAudioHardwarePropertyDefaultOutputDevice); var d = AudioObjectID(0); var sz = UInt32(4)
  AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz, &d)
  var ua = addr(kAudioDevicePropertyDeviceUID); var s: Unmanaged<CFString>?; sz = 8
  AudioObjectGetPropertyData(d, &ua, 0, nil, &sz, &s); return s!.takeRetainedValue() as String
}
func mkTap(_ n: Int) -> (AudioObjectID, CATapDescription) {
  let t = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
  t.uuid = UUID(); t.muteBehavior = .unmuted; t.isPrivate = true; t.name = "probe\(n)"
  var id = AudioObjectID(0); let e = AudioHardwareCreateProcessTap(t, &id)
  print("tap\(n) create err=\(e) id=\(id)"); return (id, t)
}
let (t1, d1) = mkTap(1), (t2, d2) = mkTap(2), (t3, d3) = mkTap(3)
let uid = defaultOut()
let desc: [String: Any] = [
  kAudioAggregateDeviceNameKey: "BetterTune-probe", kAudioAggregateDeviceUIDKey: UUID().uuidString,
  kAudioAggregateDeviceMainSubDeviceKey: uid, kAudioAggregateDeviceClockDeviceKey: uid,
  kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceIsStackedKey: false,
  kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
  kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: d1.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]]
]
var agg = AudioObjectID(0)
print("create agg err=", AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg), agg)
usleep(300_000)
for (n, s) in [("TapList", kAudioAggregateDevicePropertyTapList), ("SubTapList", kAudioAggregateDevicePropertySubTapList), ("FullSubDeviceList", kAudioAggregateDevicePropertyFullSubDeviceList), ("Composition", kAudioAggregateDevicePropertyComposition), ("Main", kAudioAggregateDevicePropertyMainSubDevice), ("Clock", kAudioAggregateDevicePropertyClockDevice)] {
  print("settable \(n):", settable(agg, s))
}
func inBufs() -> Int { var a = addr(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput); var sz = UInt32(0); AudioObjectGetPropertyDataSize(agg, &a, 0, nil, &sz); return Int(sz)/4 }
print("input streams before:", inBufs())
func readTapList() -> [String] { var a = addr(kAudioAggregateDevicePropertyTapList); var sz = UInt32(8); var arr: Unmanaged<CFArray>?; let e = AudioObjectGetPropertyData(agg, &a, 0, nil, &sz, &arr); if e != noErr { return ["err\(e)"] }; return (arr!.takeRetainedValue() as? [String]) ?? [] }
print("tapList:", readTapList())

// IO
final class Stats { var calls = 0; var lastT: UInt64 = 0; var maxGap = 0.0; var inCount = 0; var gaps: [Double] = []; var log: [(UInt64, Int, Int)] = [] }
let st = Stats()
var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
var proc: AudioDeviceIOProcID?
let e = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, inD, _, outD, _ in
  let now = mach_absolute_time()
  if st.lastT != 0 { let g = Double(now - st.lastT) * Double(tb.numer)/Double(tb.denom)/1e6; if g > st.maxGap { st.maxGap = g } ; if st.gaps.count < 20000 { st.gaps.append(g) } }
  st.lastT = now; st.calls += 1
  let inB = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inD))
  st.inCount = inB.count
  for b in UnsafeMutableAudioBufferListPointer(outD) { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
}
print("ioproc err=", e)
let se = AudioDeviceStart(agg, proc); print("start err=", se)
func run(_ ms: Int) { usleep(UInt32(ms * 1000)) }
run(500); print("calls", st.calls, "inBuffers", st.inCount, "maxGap ms", st.maxGap)
func setTaps(_ ds: [CATapDescription]) -> OSStatus {
  var a = addr(kAudioAggregateDevicePropertyTapList)
  var arr: CFArray = ds.map { $0.uuid.uuidString as CFString } as CFArray
  return AudioObjectSetPropertyData(agg, &a, 0, nil, UInt32(MemoryLayout<CFArray>.size), &arr)
}
for (label, list) in [("add tap2", [d1, d2]), ("add tap3", [d1, d2, d3]), ("remove tap2", [d1, d3]), ("remove all but tap3", [d3])] {
  let c0 = st.calls; st.maxGap = 0; st.gaps.removeAll()
  let t0 = mach_absolute_time()
  let r = setTaps(list)
  let dt = Double(mach_absolute_time() - t0) * Double(tb.numer)/Double(tb.denom)/1e6
  run(60)
  let early = st.calls - c0
  run(600)
  print("\(label): set err=\(r) setTime=\(String(format: "%.1f", dt))ms inBuffers=\(st.inCount) streams=\(inBufs()) tapList=\(readTapList().count) callsIn60ms=\(early) maxGap=\(String(format: "%.1f", st.maxGap))ms totalCalls=\(st.calls)")
}
AudioDeviceStop(agg, proc); AudioDeviceDestroyIOProcID(agg, proc!)
AudioHardwareDestroyAggregateDevice(agg)
for t in [t1, t2, t3] { AudioHardwareDestroyProcessTap(t) }
print("done")
