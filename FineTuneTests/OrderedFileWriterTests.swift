// FineTuneTests/OrderedFileWriterTests.swift
import Testing
import Foundation
@testable import FineTune

@Suite("Ordered settings writes")
struct OrderedFileWriterTests {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("OrderedWriter-\(UUID().uuidString)")
            .appendingPathComponent("settings.json")
    }

    @Test("A stale write arriving after a newer one is dropped")
    func staleWriteDropped() throws {
        let url = tempURL()
        let w = OrderedFileWriter()
        #expect(try w.write(Data("S2".utf8), to: url, generation: 2))
        #expect(try !w.write(Data("S1".utf8), to: url, generation: 1))
        #expect(try String(contentsOf: url, encoding: .utf8) == "S2")
    }

    @Test("In-order writes all land")
    func inOrder() throws {
        let url = tempURL()
        let w = OrderedFileWriter()
        try w.write(Data("S1".utf8), to: url, generation: 1)
        try w.write(Data("S2".utf8), to: url, generation: 2)
        #expect(try String(contentsOf: url, encoding: .utf8) == "S2")
    }
}
