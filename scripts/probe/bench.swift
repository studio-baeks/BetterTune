import Accelerate
import Foundation
let sr = 48000.0, secs = 20.0, N = 512, ch = 2
let blocks = Int(sr*secs)/N
var inp = (0..<N).map { _ in Float.random(in: -0.5...0.5) }
func t(_ f: () -> Void) -> Double { let s = DispatchTime.now().uptimeNanoseconds; f(); return Double(DispatchTime.now().uptimeNanoseconds - s)/1e9 }
// 10-band biquad per channel (vDSP_biquad, 10 sections)
let coeffs: [Double] = (0..<10).flatMap { i -> [Double] in [1.0+0.01*Double(i), -1.7, 0.75, -1.7, 0.74] }
var setups = (0..<ch).map { _ in vDSP_biquad_CreateSetup(coeffs, 10)! }
var delays = (0..<ch).map { _ in [Float](repeating: 0, count: 2*10+2) }
var out = [Float](repeating: 0, count: N)
let eqT = t { for _ in 0..<blocks { for c in 0..<ch { vDSP_biquad(setups[c], &delays[c], inp, 1, &out, 1, vDSP_Length(N)) } } }
// delay line (ring) with arbitrary read offset, 2ch, 200ms max
let ringN = 1<<14; var ring = [Float](repeating: 0, count: ringN*ch); var w = 0
let dly = 2400 // 50 ms
let dlT = t { for _ in 0..<blocks { for c in 0..<ch { for i in 0..<N { ring[c*ringN + ((w+i)&(ringN-1))] = inp[i] }
    for i in 0..<N { out[i] = ring[c*ringN + ((w+i-dly)&(ringN-1))] } } ; w = (w+N)&(ringN-1) } }
// polyphase sinc ASRC: 64 taps, 512 phases, linear interp between phases, ratio 1.0001
let taps = 64, phases = 512
var bank = [Float](repeating: 0, count: (phases+1)*taps)
for p in 0...phases { for k in 0..<taps { let x = Double(k - taps/2 + 1) - Double(p)/Double(phases); let s = x == 0 ? 1.0 : sin(Double.pi*x)/(Double.pi*x); let wn = 0.5+0.5*cos(Double.pi*x/Double(taps/2)); bank[p*taps+k] = Float(s*wn) } }
let hist = (0..<(N*4)).map { _ in Float.random(in: -0.5...0.5) }
var pos = 64.0; let ratio = 1.0001
var acc: Float = 0
let srcT = t { for _ in 0..<blocks { for _ in 0..<ch { pos = 64.0; for _ in 0..<N { let ip = Int(pos); let fr = pos - Double(ip); let pf = fr*Double(phases); let pi_ = Int(pf); let a = Float(pf - Double(pi_))
   var d0: Float = 0, d1: Float = 0
   hist.withUnsafeBufferPointer { h in bank.withUnsafeBufferPointer { b in vDSP_dotpr(h.baseAddress! + ip - taps/2 + 1, 1, b.baseAddress! + pi_*taps, 1, &d0, vDSP_Length(taps)); vDSP_dotpr(h.baseAddress! + ip - taps/2 + 1, 1, b.baseAddress! + (pi_+1)*taps, 1, &d1, vDSP_Length(taps)) } }
   acc += d0 + a*(d1-d0); pos += ratio } } } }
let audio = secs
print(String(format: "20 s of 48k stereo, block 512:\n EQ 10-band x2ch: %.3f s -> %.3f%% of one core\n delay line x2ch: %.3f s -> %.3f%%\n sinc ASRC 64tap/512ph x2ch (per output): %.3f s -> %.3f%%  (acc %f)", eqT, eqT/audio*100, dlT, dlT/audio*100, srcT, srcT/audio*100, acc))
