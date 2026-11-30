import CoreAudio
import AudioToolbox
import Foundation
func addr(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress { AudioObjectPropertyAddress(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain) }
func defaultOut() -> String { var a = addr(kAudioHardwarePropertyDefaultOutputDevice); var d = AudioObjectID(0); var sz = UInt32(4); AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz, &d); var ua = addr(kAudioDevicePropertyDeviceUID); var s: Unmanaged<CFString>?; sz = 8; AudioObjectGetPropertyData(d, &ua, 0, nil, &sz, &s); return s!.takeRetainedValue() as String }
func procObj(_ pid: pid_t) -> AudioObjectID { var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject); var p = pid; var o = AudioObjectID(0); var sz = UInt32(4); AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(4), &p, &sz, &o); return o }
let uid = defaultOut()
let pr = Process(); pr.executableURL = URL(fileURLWithPath: "/usr/bin/afplay"); pr.arguments = ["-v", "0.02", "tone.wav"]; try! pr.run(); usleep(800_000)
let po = procObj(pr.processIdentifier)
final class Log { var blocks = [Double: [Float]](); var n = 0 }
func make(_ name: String, _ log: Log, drift: Bool, device: Bool) -> (AudioObjectID, AudioDeviceIOProcID?, AudioObjectID) {
  let t = CATapDescription(stereoMixdownOfProcesses: [po]); t.uuid = UUID(); t.muteBehavior = .unmuted; t.isPrivate = true; t.name = name
  var tid = AudioObjectID(0); AudioHardwareCreateProcessTap(t, &tid)
  let desc: [String: Any] = [kAudioAggregateDeviceNameKey: "BetterTune-probe-\(name)", kAudioAggregateDeviceUIDKey: UUID().uuidString, kAudioAggregateDeviceMainSubDeviceKey: uid, kAudioAggregateDeviceClockDeviceKey: uid, kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]], kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: t.uuid.uuidString, kAudioSubTapDriftCompensationKey: drift]]]
  var agg = AudioObjectID(0); AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg); usleep(200_000)
  var proc: AudioDeviceIOProcID?
  AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, inD, _, outD, outT in
    if log.n < 400 { let b = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inD))[0]; if let d = b.mData { let n = Int(b.mDataByteSize)/4; log.blocks[outT.pointee.mSampleTime] = Array(UnsafeBufferPointer(start: d.assumingMemoryBound(to: Float.self), count: n)); log.n += 1 } }
    for b in UnsafeMutableAudioBufferListPointer(outD) { if let q = b.mData { memset(q, 0, Int(b.mDataByteSize)) } }
  }
  return (agg, proc, tid)
}
for drift in [false, true] {
  let la = Log(), lb = Log()
  let a = make("A", la, drift: drift, device: true); AudioDeviceStart(a.0, a.1); usleep(600_000)
  let b = make("B", lb, drift: drift, device: true); AudioDeviceStart(b.0, b.1); usleep(1_200_000)
  AudioDeviceStop(a.0, a.1); AudioDeviceStop(b.0, b.1)
  print("po", po, "A blocks", la.blocks.count, "B blocks", lb.blocks.count, "first sample peak", la.blocks.values.first?.max() ?? -1)
  var same = 0, diff = 0; var maxd: Float = 0; var lagHist = [Int: Int]()
  for (k, vb) in lb.blocks { if let va = la.blocks[k] { if va.count == vb.count { var m: Float = 0; for i in 0..<va.count { m = max(m, abs(va[i]-vb[i])) }; maxd = max(maxd, m); if m == 0 { same += 1 } else { diff += 1
        // find lag in frames (interleaved stereo) minimizing diff within +-64 frames
        var best = 0, bestE = Float.greatestFiniteMagnitude
        for lag in -900...900 { var e: Float = 0; var c = 0; for i in stride(from: 1000, to: 1000+2*200, by: 2) { let j = i + 2*lag + 0; if j >= 0 && j < vb.count { e += abs(va[i]-vb[j]); c += 1 } }; if c > 0 && e/Float(c) < bestE { bestE = e/Float(c); best = lag } }
        lagHist[best, default: 0] += 1 } } } }
  print("drift=\(drift): blocks compared same-outS: identical \(same), different \(diff), max abs diff \(maxd), best-lag histogram (frames, B vs A) \(lagHist)")
  AudioDeviceDestroyIOProcID(a.0, a.1!); AudioDeviceDestroyIOProcID(b.0, b.1!); AudioHardwareDestroyAggregateDevice(a.0); AudioHardwareDestroyAggregateDevice(b.0); AudioHardwareDestroyProcessTap(a.2); AudioHardwareDestroyProcessTap(b.2)
}
pr.terminate()
