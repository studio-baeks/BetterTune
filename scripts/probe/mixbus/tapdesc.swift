import CoreAudio
import AudioToolbox
import Foundation
func addr(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress { AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: kAudioObjectPropertyElementMain) }
func settable(_ id: AudioObjectID, _ s: AudioObjectPropertySelector) -> String { var a = addr(s); var b = DarwinBoolean(false); let e = AudioObjectIsPropertySettable(id, &a, &b); return e == noErr ? "\(b.boolValue)" : "err\(e)" }
func defaultOut() -> String { var a = addr(kAudioHardwarePropertyDefaultOutputDevice); var d = AudioObjectID(0); var sz = UInt32(4); AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz, &d); var ua = addr(kAudioDevicePropertyDeviceUID); var s: Unmanaged<CFString>?; sz = 8; AudioObjectGetPropertyData(d, &ua, 0, nil, &sz, &s); return s!.takeRetainedValue() as String }
func procObj(_ pid: pid_t) -> AudioObjectID { var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject); var p = pid; var o = AudioObjectID(0); var sz = UInt32(4); AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(4), &p, &sz, &o); return o }

let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay"); p.arguments = ["-v", "0.02", "tone.wav"]; try! p.run()
usleep(800_000)
let po = procObj(p.processIdentifier); print("afplay pid", p.processIdentifier, "procObj", po)

// tap with EMPTY include list
let t = CATapDescription(stereoMixdownOfProcesses: [])
t.uuid = UUID(); t.muteBehavior = .unmuted; t.isPrivate = true; t.name = "slot0"
var tid = AudioObjectID(0); print("empty tap create err", AudioHardwareCreateProcessTap(t, &tid), tid)
for (n, s) in [("Description", kAudioTapPropertyDescription), ("Format", kAudioTapPropertyFormat), ("UID", kAudioTapPropertyUID)] { print("tap settable \(n):", settable(tid, s)) }

let uid = defaultOut()
let desc: [String: Any] = [kAudioAggregateDeviceNameKey: "BetterTune-probe2", kAudioAggregateDeviceUIDKey: UUID().uuidString, kAudioAggregateDeviceMainSubDeviceKey: uid, kAudioAggregateDeviceClockDeviceKey: uid, kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]], kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: t.uuid.uuidString, kAudioSubTapDriftCompensationKey: false]]]
var agg = AudioObjectID(0); print("agg", AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg), agg); usleep(300_000)

final class S { var calls = 0; var peak: Float = 0; var lastT: UInt64 = 0; var maxGap = 0.0; var inBufs = 0; var inFrames = 0 }
let st = S(); var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
var proc: AudioDeviceIOProcID?
AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, inD, _, outD, _ in
  let now = mach_absolute_time(); if st.lastT != 0 { let g = Double(now - st.lastT) * Double(tb.numer)/Double(tb.denom)/1e6; if g > st.maxGap { st.maxGap = g } }; st.lastT = now; st.calls += 1
  let ib = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inD)); st.inBufs = ib.count
  var pk: Float = 0
  for b in ib { if let d = b.mData { let n = Int(b.mDataByteSize)/4; let f = d.assumingMemoryBound(to: Float.self); st.inFrames = n / Int(b.mNumberChannels); for i in 0..<n { pk = max(pk, abs(f[i])) } } }
  st.peak = max(st.peak, pk)
  for b in UnsafeMutableAudioBufferListPointer(outD) { if let q = b.mData { memset(q, 0, Int(b.mDataByteSize)) } }
}
print("start", AudioDeviceStart(agg, proc))
usleep(600_000); print("empty slot: calls", st.calls, "peak", st.peak, "inBufs", st.inBufs, "frames", st.inFrames, "gap", st.maxGap)

// read description
var da = addr(kAudioTapPropertyDescription); var out: Unmanaged<CATapDescription>?; var sz = UInt32(8)
let ge = AudioObjectGetPropertyData(tid, &da, 0, nil, &sz, &out); print("get desc err", ge, out != nil)
if let o = out {
  let cur = o.takeRetainedValue()
  print("desc:", cur.name, cur.uuid, cur.processes, cur.isMixdown, cur.isExclusive, cur.muteBehavior.rawValue)
  func trySet(_ label: String, _ d: CATapDescription) {
    var obj: Unmanaged<CATapDescription> = Unmanaged.passUnretained(d)
    var e = AudioObjectSetPropertyData(tid, &da, 0, nil, 8, &obj); print(label, "unmanaged ptr err", e)
    var dd = d
    e = withUnsafeMutablePointer(to: &dd) { AudioObjectSetPropertyData(tid, &da, 0, nil, 8, $0) }; print(label, "object ref err", e)
    if let data = try? NSKeyedArchiver.archivedData(withRootObject: d, requiringSecureCoding: false) {
      var cf = data as CFData; e = AudioObjectSetPropertyData(tid, &da, 0, nil, 8, &cf); print(label, "archived CFData err", e)
    }
  }
  trySet("unchanged", cur)
  let d2 = CATapDescription(stereoMixdownOfProcesses: [po]); d2.uuid = cur.uuid; d2.muteBehavior = .unmuted; d2.isPrivate = true; d2.name = "slot0"
  trySet("changed", d2)
  usleep(500_000); print("peak", st.peak, "maxGap", st.maxGap)
}
AudioDeviceStop(agg, proc); AudioDeviceDestroyIOProcID(agg, proc!); AudioHardwareDestroyAggregateDevice(agg); AudioHardwareDestroyProcessTap(tid); p.terminate()
print("done")
