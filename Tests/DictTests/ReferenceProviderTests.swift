import Foundation
import Testing
@testable import Dict

/// A source that knows a fixed word list, to tell which provider an operation used.
private struct FixedProvider: ReferenceProvider {
    let source: ReferenceSource
    let words: Set<String>
    var providesBadges: Bool { false }
    func isWord(_ word: String) -> Bool { words.contains(word.lowercased()) }
    @MainActor func resolve(_ word: String) -> (entry: ECDictEntry?, lemma: String?) { (nil, nil) }
    @MainActor func lookup(_ word: String) -> ECDictEntry? { nil }
    @MainActor func hasPhrase(_ phrase: String) -> Bool { false }
    @MainActor func phraseTemplates(containing forms: [String]) -> [String] { [] }
}

/// `Reference.selected` is process-wide and other suites read it while they run, so a test changes it only for the few
/// microseconds a check needs (never across an `await` or a sleep) and puts it back; everything else is done with pins.
@Suite(.serialized) struct ReferenceProviderTests {
    private func brieflySelected<T>(_ provider: ReferenceProvider, _ body: () -> T) -> T {
        let before = Reference.selected
        Reference.selected = provider
        defer { Reference.selected = before }
        return body()
    }

    @Test func theDefaultSourceIsECDICT() {
        #expect(Reference.current.source == .ecdict)
        #expect(Reference.current.providesBadges)
    }

    @Test func thePinnedProviderAnswersTheCaptureCodesWordCheck() {
        let fixed = FixedProvider(source: .apple, words: ["zzyzx"])
        Reference.pin(fixed) {
            #expect(Reference.isWord("Zzyzx"))
            #expect(!Reference.isWord("record"))
            #expect(Reference.current.source == .apple)
        }
    }

    @Test func theSelectedProviderIsWhatAnUnpinnedCheckReads() {
        let seen = brieflySelected(FixedProvider(source: .apple, words: ["zzyzx"])) { (Reference.isWord("zzyzx"), Reference.current.source) }
        #expect(seen.0 && seen.1 == .apple)
        #expect(Reference.current.source == .ecdict, "put back")
    }

    @Test func aPinnedOperationKeepsItsSourceWhenTheSettingChanges() async {
        let first = FixedProvider(source: .ecdict, words: ["alpha"])
        let second = FixedProvider(source: .apple, words: ["beta"])
        let go = Flag(), done = Flag()
        let pinned = Reference.pin(first) {
            // Started inside the pinned scope, so it inherits the pin and reads it after the setting has changed.
            Task { () -> (Bool, Bool) in
                while !go.isSet { await Task.yield() }
                defer { done.set() }
                return (Reference.isWord("alpha"), Reference.isWord("beta"))
            }
        }
        let before = Reference.selected
        Reference.selected = second
        go.set()
        while !done.isSet { await Task.yield() }
        let outside = (Reference.isWord("beta"), Reference.isWord("alpha"))
        Reference.selected = before
        let seen = await pinned.value
        #expect(seen.0 && !seen.1, "the pinned task saw the provider it started on")
        #expect(outside.0 && !outside.1, "outside the pin the new setting was in force")
    }

    @Test func aDetachedTaskStartsCleanSoWorkHandedToOnePinsAgain() async {
        let first = FixedProvider(source: .ecdict, words: ["alpha"])
        await Reference.pinned(first) {
            let inherited = await Task { Reference.isWord("alpha") }.value
            let repinned = await Task.detached { Reference.pin(first) { Reference.isWord("alpha") } }.value
            // Detached: reads the setting (the real source, which has badges; `first` has none), not the pin.
            let detached = await Task.detached { Reference.current.providesBadges }.value
            #expect(inherited && repinned && detached, "a detached task reads the setting, which is why the capture code pins inside it")
        }
    }

    @Test func aBareInflectionIsWhatTheSourceSays() {
        var entry = ECDictEntry(word: "allowing", translations: [], tags: [], collinsStars: 3, oxford3000: true, lemma: "allow")
        #expect(!entry.isBareInflection)
        entry.inflectionOnly = true
        #expect(entry.isBareInflection)
        entry.inflectionOnly = false
        #expect(!entry.isBareInflection)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}
