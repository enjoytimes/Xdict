import Foundation
import XCTest
@testable import Dict

final class AuditSpeechCacheTests: XCTestCase {
    private func withCache(limit: Int = 50_000_000, _ body: (SpeechCache) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("audit-speech-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(SpeechCache(directory: directory, limit: limit))
    }

    func testTrimRunsEverySixteenSuccessfulWrites() throws {
        try withCache(limit: 0) { cache in
            for index in 0..<15 {
                cache.store(Data([UInt8(index)]), for: "audio")
                XCTAssertEqual(cache.audio(for: "audio"), Data([UInt8(index)]))
            }
            cache.store(Data([15]), for: "audio")
            XCTAssertNil(cache.audio(for: "audio"))
            for _ in 0..<15 { cache.store(Data([1]), for: "audio") }
            XCTAssertEqual(cache.audio(for: "audio"), Data([1]))
            cache.store(Data([2]), for: "audio")
            XCTAssertNil(cache.audio(for: "audio"))
        }
    }

    func testFailedWritesDoNotAdvanceTrimCadence() throws {
        try withCache(limit: 0) { cache in
            for _ in 0..<15 { cache.store(Data([1]), for: "audio") }
            // The destination is a directory, so atomic replacement fails without changing the cached audio.
            let blocked = cache.directory.appendingPathComponent("blocked", isDirectory: true)
            try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
            for _ in 0..<20 { cache.store(Data([2]), for: "blocked") }
            XCTAssertEqual(cache.audio(for: "audio"), Data([1]))
            try FileManager.default.removeItem(at: blocked)
            cache.store(Data([3]), for: "audio")
            XCTAssertNil(cache.audio(for: "audio"))
        }
    }

    func testExplicitTrimEnforcesLimitAndRestartsCadence() throws {
        try withCache(limit: 0) { cache in
            for _ in 0..<10 { cache.store(Data([1]), for: "audio") }
            cache.trim()
            XCTAssertNil(cache.audio(for: "audio"))
            for _ in 0..<15 { cache.store(Data([2]), for: "audio") }
            XCTAssertEqual(cache.audio(for: "audio"), Data([2]))
            cache.store(Data([3]), for: "audio")
            XCTAssertNil(cache.audio(for: "audio"))
        }
    }

    func testReadRefreshesRecencyBeforeExplicitEviction() throws {
        try withCache(limit: 20) { cache in
            let one = Data(repeating: 1, count: 10)
            let two = Data(repeating: 2, count: 10)
            let three = Data(repeating: 3, count: 10)
            cache.store(one, for: "one")
            cache.store(two, for: "two")
            // Fixed old dates avoid relying on filesystem timestamp precision or sleeps.
            for key in ["one", "two"] {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)],
                                                       ofItemAtPath: cache.directory.appendingPathComponent(key).path)
            }
            XCTAssertEqual(cache.audio(for: "one"), one)
            cache.store(three, for: "three")
            cache.trim()
            XCTAssertNil(cache.audio(for: "two"))
            XCTAssertEqual(cache.audio(for: "one"), one)
            XCTAssertEqual(cache.audio(for: "three"), three)
        }
    }

    func testConcurrentReadWriteAndTrimNeverExposePartialAudio() throws {
        try withCache { cache in
            let payloads = (0..<8).map { Data(repeating: UInt8($0), count: 32_768 + $0) }
            cache.store(payloads[0], for: "shared")
            DispatchQueue.concurrentPerform(iterations: 256) { index in
                cache.store(payloads[index % payloads.count], for: "shared")
                if index % 3 == 0 { cache.trim() }
                cache.limit = 50_000_000
                XCTAssertEqual(cache.limit, 50_000_000)
                guard let audio = cache.audio(for: "shared") else {
                    XCTFail("An entry below the byte limit must survive concurrent trims")
                    return
                }
                XCTAssertTrue(payloads.contains(audio), "Readers must see one complete atomic write")
            }
            let files = try FileManager.default.contentsOfDirectory(at: cache.directory, includingPropertiesForKeys: nil)
            XCTAssertEqual(files.map(\.lastPathComponent), ["shared"])
        }
    }

    func testCacheKeyNormalizationRemainsCompatible() {
        XCTAssertEqual(SpeechCache.key(for: "A  sentence.\n", voice: "v"),
                       SpeechCache.key(for: "A sentence.", voice: "v"))
        XCTAssertNotEqual(SpeechCache.key(for: "A sentence.", voice: "v"),
                          SpeechCache.key(for: "A sentence.", voice: "w"))
    }
}
