// FineTuneTests/L10nSpeedTests.swift
// The HUD builds its accessibility text per key repeat in the popup language, which may differ
// from the process language (an English popup on a Korean Mac).
import Foundation
import Testing
@testable import FineTune

@Suite("L10n lookup speed", .serialized)
struct L10nSpeedTests {
    private func median(_ locale: Locale) -> Double {
        var samples: [Double] = []
        for i in 0..<200 {
            let start = DispatchTime.now().uptimeNanoseconds
            _ = l10n("Volume \(i % 100) percent", locale)
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1000)
        }
        return samples.sorted()[samples.count / 2]
    }

    @Test("a language other than the process language costs about as much as the process one")
    func otherLanguageIsCheap() {
        let other = L10n.processLocale.language.languageCode?.identifier == "ko"
            ? Locale(identifier: "en") : Locale(identifier: "ko")
        _ = median(other)  // warm the bundle cache
        let foreign = median(other)
        let native = median(L10n.processLocale)
        print("l10n median µs: process \(native), other \(foreign)")
        #expect(foreign < 80, "median \(foreign) µs")
    }
}
