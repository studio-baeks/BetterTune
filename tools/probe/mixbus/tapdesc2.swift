import CoreAudio
import AudioToolbox
import Foundation
func addr(_ s: AudioObjectPropertySelector) -> AudioObjectPropertyAddress { AudioObjectPropertyAddress(mSelector: s, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain) }
func procObj(_ pid: pid_t) -> AudioObjectID { var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject); var p = pid; var o = AudioObjectID(0); var sz = UInt32(4); AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(4), &p, &sz, &o); return o }
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay"); p.arguments = ["-v", "0.02", "tone.wav"]; try! p.run(); usleep(800_000)
let po = procObj(p.processIdentifier)
let t = CATapDescription(stereoMixdownOfProcesses: []); t.uuid = UUID(); t.muteBehavior = .unmuted; t.isPrivate = true; t.name = "s"
var tid = AudioObjectID(0); print("create", AudioHardwareCreateProcessTap(t, &tid))
var da = addr(kAudioTapPropertyDescription)
let d2 = CATapDescription(stereoMixdownOfProcesses: [po]); d2.uuid = t.uuid; d2.muteBehavior = .unmuted; d2.isPrivate = true; d2.name = "s"
var u = Unmanaged.passUnretained(d2)
print("standalone tap set desc err", AudioObjectSetPropertyData(tid, &da, 0, nil, 8, &u))
var sz = UInt32(8); var out: Unmanaged<CATapDescription>?; AudioObjectGetPropertyData(tid, &da, 0, nil, &sz, &out); print("now processes", out!.takeRetainedValue().processes)
AudioHardwareDestroyProcessTap(tid); p.terminate()
