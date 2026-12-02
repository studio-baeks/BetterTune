import CoreAudio
import AudioToolbox
import Foundation
var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
func ns(_ t: UInt64) -> Double { Double(t) * Double(tb.numer)/Double(tb.denom) }
func addr(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress { AudioObjectPropertyAddress(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain) }
func defaultOut() -> String { var a = addr(kAudioHardwarePropertyDefaultOutputDevice); var d = AudioObjectID(0); var sz = UInt32(4); AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz, &d); var ua = addr(kAudioDevicePropertyDeviceUID); var s: Unmanaged<CFString>?; sz = 8; AudioObjectGetPropertyData(d, &ua, 0, nil, &sz, &s); return s!.takeRetainedValue() as String }
let uid = defaultOut()
struct Rec { var call: UInt64; var inS: Double; var outS: Double; var outH: UInt64; var inH: UInt64; var frames: Int }
final class Log { var recs = [Rec](); init() { recs.reserveCapacity(4000) } }
func make(_ name: String, _ log: Log) -> (AudioObjectID, AudioDeviceIOProcID?, [AudioObjectID]) {
  let t = CATapDescription(stereoGlobalTapButExcludeProcesses: []); t.uuid = UUID(); t.muteBehavior = .unmuted; t.isPrivate = true; t.name = name
  var tid = AudioObjectID(0); AudioHardwareCreateProcessTap(t, &tid)
  let desc: [String: Any] = [kAudioAggregateDeviceNameKey: "BetterTune-probe-\(name)", kAudioAggregateDeviceUIDKey: UUID().uuidString, kAudioAggregateDeviceMainSubDeviceKey: uid, kAudioAggregateDeviceClockDeviceKey: uid, kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]], kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: t.uuid.uuidString, kAudioSubTapDriftCompensationKey: false]]]
  var agg = AudioObjectID(0); AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg); usleep(200_000)
  var proc: AudioDeviceIOProcID?
  AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { now, inD, inT, outD, outT in
    let c = mach_absolute_time()
    if log.recs.count < 4000 { let fr = Int(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inD))[0].mDataByteSize) / 8
      log.recs.append(Rec(call: c, inS: inT.pointee.mSampleTime, outS: outT.pointee.mSampleTime, outH: outT.pointee.mHostTime, inH: inT.pointee.mHostTime, frames: fr)) }
    for b in UnsafeMutableAudioBufferListPointer(outD) { if let q = b.mData { memset(q, 0, Int(b.mDataByteSize)) } }
  }
  return (agg, proc, [tid])
}
let la = Log(), lb = Log()
let a = make("A", la); AudioDeviceStart(a.0, a.1); usleep(700_000)
let b = make("B", lb); AudioDeviceStart(b.0, b.1); usleep(1_200_000)
AudioDeviceStop(a.0, a.1); AudioDeviceStop(b.0, b.1)
print("A calls", la.recs.count, "B calls", lb.recs.count); if la.recs.count < 5 || lb.recs.count < 5 { print("start errs"); exit(1) }
let ra = Array(la.recs.suffix(30)), rb = Array(lb.recs.suffix(30))
print("A frames", ra.last!.frames, "outS step", ra.last!.outS - ra[ra.count-2].outS, " in-vs-out sampleTime diff (frames):", ra.last!.outS - ra.last!.inS)
print("B frames", rb.last!.frames, "outS step", rb.last!.outS - rb[rb.count-2].outS, " in-vs-out sampleTime diff (frames):", rb.last!.outS - rb.last!.inS)
// compare out sample-time lattice: outS mod frames
print("A outS mod frames:", ra.last!.outS.truncatingRemainder(dividingBy: Double(ra.last!.frames)), "B:", rb.last!.outS.truncatingRemainder(dividingBy: Double(rb.last!.frames)))
// find B record with matching outS to some A record
let aMap = Dictionary(uniqueKeysWithValues: la.recs.map { ($0.outS, $0) })
var matched = 0, deltas = [Double]()
for r in lb.recs { if let m = aMap[r.outS] { matched += 1; deltas.append((ns(r.call) - ns(m.call))/1e6); if abs(Double(r.outH) - Double(m.outH)) > 0 { } } }
print("B records with identical outS as an A record:", matched, "of", lb.recs.count)
if !deltas.isEmpty { print("callback wall-clock offset B-A for same outS (ms): min \(deltas.min()!) max \(deltas.max()!) mean \(deltas.reduce(0,+)/Double(deltas.count))") }
// output host time difference for matching
var hd = [Double](); for r in lb.recs { if let m = aMap[r.outS] { hd.append((ns(r.outH) - ns(m.outH))/1e6) } }
if !hd.isEmpty { print("outputHostTime B-A (ms): min \(hd.min()!) max \(hd.max()!)") }
// raw nearest: A's outS values near B's
print("A outS sample:", la.recs.suffix(3).map { $0.outS }, "B outS sample:", lb.recs.suffix(3).map { $0.outS })
print("A inS sample:", la.recs.suffix(3).map { $0.inS })
var offs = [Double]()
for r in lb.recs.suffix(80) { var best = Double.greatestFiniteMagnitude; for m in la.recs { let d = (ns(r.call) - ns(m.call))/1e6; if abs(d) < abs(best) { best = d } }; offs.append(best) }
print("B callback minus nearest A callback (ms): min \(offs.min()!) max \(offs.max()!) mean \(offs.reduce(0,+)/Double(offs.count))")
var offH = [Double](); for r in lb.recs.suffix(80) { var best = Double.greatestFiniteMagnitude; for m in la.recs { let d = (ns(r.outH) - ns(m.outH))/1e6; if abs(d) < abs(best) { best = d } }; offH.append(best) }
print("B outputHostTime minus nearest A outputHostTime (ms): min \(offH.min()!) max \(offH.max()!)")
let cyc = (ns(ra.last!.call) - ns(ra[ra.count-2].call))/1e6; print("cycle ms", cyc)
