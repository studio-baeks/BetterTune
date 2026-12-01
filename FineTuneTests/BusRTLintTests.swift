// FineTuneTests/BusRTLintTests.swift
// Design 12 S4 lint: files that hold audio-thread code must not mention queues, logging,
// locks or String construction.
import Foundation
import Testing

@Suite("Bus RT lint")
struct BusRTLintTests {
    private static let forbidden = ["DispatchQueue", "Logger(", "NSLock", "os_unfair_lock", "OSAllocatedUnfairLock", "String(", "print(", "NSLog", "objc_"]
    nonisolated static let files = [
        "Audio/Bus/BusIO.swift",
        "Audio/Bus/Core/AppStrip.swift",
        "Audio/Bus/Core/BusEQ.swift",
        "Audio/Bus/Core/BusInternalSource.swift",
        "Audio/Bus/Core/BusLeveler.swift",
        "Audio/Bus/Core/BusLoadMeter.swift",
        "Audio/Bus/Core/BusMath.swift",
        "Audio/Bus/Core/LaneChain.swift",
        "Audio/Bus/Core/MasterChain.swift",
        "Audio/AU/AUChainSlot.swift",
        "Audio/AU/AUChain.swift"
    ]

    @Test("RT files avoid forbidden constructs", arguments: files)
    func clean(path: String) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("FineTune")
        let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
            for token in Self.forbidden {
                #expect(!line.contains(token), "\(path): \(token) in `\(line)`")
            }
        }
    }
}
