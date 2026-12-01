// FineTuneTests/AutoEQCatalogRefreshTests.swift
// Catalog refresh must not replace a good catalog with garbage, and must reindex search.
import Testing
import Foundation
@testable import FineTune

@MainActor
@Suite("AutoEQ catalog refresh")
struct AutoEQCatalogRefreshTests {
    private func makeCacheDir(entries: Int, ageDays: Double = 0) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AutoEQRefresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let list = (0..<entries).map {
            AutoEQCatalogEntry(id: "cached-\($0)", name: "Cached \($0)", measuredBy: "oratory1990", relativePath: "oratory1990/over-ear/Cached \($0)")
        }
        let file = dir.appendingPathComponent("autoeq-catalog.json")
        try JSONEncoder().encode(list).write(to: file)
        if ageDays > 0 {
            let old = Date().addingTimeInterval(-ageDays * 86400)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        }
        return dir
    }

    private func stub(_ body: String, status: Int = 200) -> (URL) async throws -> (Data, URLResponse) {
        { url in
            (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func index(count: Int, extra: String? = nil) -> String {
        var lines = (0..<count).map { "- [Phone \($0)](./oratory1990/over-ear/Phone%20\($0)) by oratory1990" }
        if let extra { lines.append("- [\(extra)](./oratory1990/over-ear/\(extra)) by oratory1990") }
        return lines.joined(separator: "\n")
    }

    @Test("A 200 response that is not an index keeps the cached catalog and cache file")
    func garbageKeepsCatalog() async throws {
        let dir = try makeCacheDir(entries: 150)
        let fetcher = AutoEQFetcher(cacheDirectory: dir, dataLoader: stub("<html>portal</html>"))
        await fetcher.loadCatalog()
        #expect(fetcher.catalog.count == 150)
        await fetcher.refreshCatalogFromGitHub()
        #expect(fetcher.catalog.count == 150)
        let data = try Data(contentsOf: dir.appendingPathComponent("autoeq-catalog.json"))
        #expect(try JSONDecoder().decode([AutoEQCatalogEntry].self, from: data).count == 150)
    }

    @Test("Garbage with no cache reports an error instead of an empty catalog")
    func garbageNoCache() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AutoEQRefresh-\(UUID().uuidString)")
        let fetcher = AutoEQFetcher(cacheDirectory: dir, dataLoader: stub("<html>portal</html>"))
        await fetcher.loadCatalog()
        #expect(fetcher.catalogState == .error("Empty catalog"))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("autoeq-catalog.json").path))
    }

    @Test("A stale-cache refresh reindexes search")
    func staleRefreshReindexes() async throws {
        let dir = try makeCacheDir(entries: 3, ageDays: 30)
        let fetcher = AutoEQFetcher(cacheDirectory: dir, dataLoader: stub(index(count: 150, extra: "Zeta Unique")))
        let manager = AutoEQProfileManager(fetcher: fetcher)
        var found = false
        for _ in 0..<2000 {
            if manager.search(query: "Zeta Unique").totalCount > 0 { found = true; break }
            await Task.yield()
        }
        #expect(found)
    }

    private final class Counter: @unchecked Sendable { var n = 0 }

    @Test("An implausibly small fresh cache is refetched")
    func smallCacheRefetched() async throws {
        for size in [0, 50] {
            let dir = try makeCacheDir(entries: size)
            let calls = Counter()
            let body = index(count: 150)
            let fetcher = AutoEQFetcher(cacheDirectory: dir, dataLoader: { url in
                calls.n += 1
                return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
            await fetcher.loadCatalog()
            #expect(calls.n == 1)
            #expect(fetcher.catalog.count == 150)
        }
    }

    @Test("A plausible fresh cache is used without a fetch")
    func goodCacheNotRefetched() async throws {
        let dir = try makeCacheDir(entries: 150)
        let calls = Counter()
        let fetcher = AutoEQFetcher(cacheDirectory: dir, dataLoader: { url in
            calls.n += 1
            return (Data(), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        await fetcher.loadCatalog()
        #expect(calls.n == 0)
        #expect(fetcher.catalog.count == 150)
    }
}
