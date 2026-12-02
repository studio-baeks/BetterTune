import CoreAudio
import AudioToolbox
import Foundation
func addr(_ s: AudioObjectPropertySelector, _ sc: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress { AudioObjectPropertyAddress(mSelector: s, mScope: sc, mElement: kAudioObjectPropertyElementMain) }
func defaultOutDev() -> AudioObjectID { var a = addr(kAudioHardwarePropertyDefaultOutputDevice); var d = AudioObjectID(0); var sz = UInt32(4); AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz, &d); return d }
func uidOf(_ d: AudioObjectID) -> String { var ua = addr(kAudioDevicePropertyDeviceUID); var s: Unmanaged<CFString>?; var sz = UInt32(8); AudioObjectGetPropertyData(d, &ua, 0, nil, &sz, &s); return s!.takeRetainedValue() as String }
func u32(_ d: AudioObjectID, _ s: AudioObjectPropertySelector, _ sc: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32 { var a = addr(s, sc); var v = UInt32(0); var sz = UInt32(4); AudioObjectGetPropertyData(d, &a, 0, nil, &sz, &v); return v }
func f64(_ d: AudioObjectID, _ s: AudioObjectPropertySelector) -> Float64 { var a = addr(s); var v = Float64(0); var sz = UInt32(8); AudioObjectGetPropertyData(d, &a, 0, nil, &sz, &v); return v }
let hw = defaultOutDev(); let uid = uidOf(hw)
print("hw: rate", f64(hw, kAudioDevicePropertyNominalSampleRate), "buf", u32(hw, kAudioDevicePropertyBufferFrameSize), "latOut", u32(hw, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput), "safetyOut", u32(hw, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput))
var ra = addr(kAudioDevicePropertyBufferFrameSizeRange); var rng = AudioValueRange(); var rsz = UInt32(16); AudioObjectGetPropertyData(hw, &ra, 0, nil, &rsz, &rng); print("range", rng.mMinimum, rng.mMaximum)
let t = CATapDescription(stereoGlobalTapButExcludeProcesses: []); t.uuid = UUID(); t.muteBehavior = .unmuted; t.isPrivate = true
var tid = AudioObjectID(0); AudioHardwareCreateProcessTap(t, &tid)
let desc: [String: Any] = [kAudioAggregateDeviceNameKey: "BetterTune-probe-buf", kAudioAggregateDeviceUIDKey: UUID().uuidString, kAudioAggregateDeviceMainSubDeviceKey: uid, kAudioAggregateDeviceClockDeviceKey: uid, kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]], kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: t.uuid.uuidString, kAudioSubTapDriftCompensationKey: false]]]
var agg = AudioObjectID(0); AudioHardwareCreateAggregateDevice(desc as CFDictionary, &agg); usleep(200_000)
print("agg: rate", f64(agg, kAudioDevicePropertyNominalSampleRate), "buf", u32(agg, kAudioDevicePropertyBufferFrameSize), "latOut", u32(agg, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput), "latIn", u32(agg, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput), "safOut", u32(agg, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput), "safIn", u32(agg, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeInput))
final class L { var d = [Double](); var fr = 0 }
for size in [512, 256, 128, 512] {
  var a = addr(kAudioDevicePropertyBufferFrameSize); var v = UInt32(size)
  let e = AudioObjectSetPropertyData(agg, &a, 0, nil, 4, &v)
  usleep(200_000)
  let l = L(); var proc: AudioDeviceIOProcID?
  AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, inD, inT, outD, outT in
    if l.d.count < 200 { l.d.append(outT.pointee.mSampleTime - inT.pointee.mSampleTime); l.fr = Int(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inD))[0].mDataByteSize) / 8 }
    for b in UnsafeMutableAudioBufferListPointer(outD) { if let q = b.mData { memset(q, 0, Int(b.mDataByteSize)) } }
  }
  AudioDeviceStart(agg, proc); usleep(500_000); AudioDeviceStop(agg, proc); AudioDeviceDestroyIOProcID(agg, proc!)
  print("request \(size) err \(e) -> agg buf \(u32(agg, kAudioDevicePropertyBufferFrameSize)) hw buf \(u32(hw, kAudioDevicePropertyBufferFrameSize)) callbackFrames \(l.fr) out-in sampleTime delta: \(Set(l.d.dropFirst(5)))")
}
AudioHardwareDestroyAggregateDevice(agg); AudioHardwareDestroyProcessTap(tid)
print("final hw buf", u32(hw, kAudioDevicePropertyBufferFrameSize))
