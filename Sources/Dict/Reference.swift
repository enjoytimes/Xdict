import Foundation

/// Where Dict's word knowledge comes from: which strings are words, what an inflection is an inflection of, which
/// multi-word entries exist, and the Chinese glosses given to the model where Merriam-Webster has no definitions.
enum ReferenceSource: String, CaseIterable, Sendable {
    /// The bundled ECDICT database. The only source on iPhone.
    case ecdict
    /// Apple's own Oxford dictionaries (NOAD, Oxford Chinese Dictionary), read from the Mac's dictionary assets.
    case apple

    var displayName: String {
        switch self {
        case .ecdict: "ECDICT"
        case .apple: "Apple 词典（牛津）"
        }
    }
}

protocol ReferenceProvider: Sendable {
    var source: ReferenceSource { get }
    /// Whether the source has exam tags, Collins stars and the Oxford 3000 to show beside a word.
    var providesBadges: Bool { get }
    /// Whether `word` is a word, in any case. Called from capture work off the main actor, so it must not wait on it.
    func isWord(_ word: String) -> Bool
    /// The entry to show for `word`, and the base form Merriam-Webster may answer with.
    @MainActor func resolve(_ word: String) -> (entry: ECDictEntry?, lemma: String?)
    /// The word's own entry, with every base form it names.
    @MainActor func lookup(_ word: String) -> ECDictEntry?
    /// Whether the source lists `phrase` as written ("break down", "change one's mind").
    @MainActor func hasPhrase(_ phrase: String) -> Bool
    /// Dictionary phrases ("take something into account") that contain one of `forms`, for matching against a sentence
    /// with `PhraseFinder.matches`. Empty for a source that lists phrases only as plain strings.
    @MainActor func phraseTemplates(containing forms: [String]) -> [String]
}

struct ECDictProvider: ReferenceProvider {
    var source: ReferenceSource { .ecdict }
    var providesBadges: Bool { true }
    func isWord(_ word: String) -> Bool { ECDict.isWord(word) }
    @MainActor func resolve(_ word: String) -> (entry: ECDictEntry?, lemma: String?) { ECDict.shared.resolve(word) }
    @MainActor func lookup(_ word: String) -> ECDictEntry? { ECDict.shared.lookup(word) }
    @MainActor func hasPhrase(_ phrase: String) -> Bool { ECDict.shared.hasEntry(phrase) }
    @MainActor func phraseTemplates(containing forms: [String]) -> [String] { [] }
}

/// The provider in force. Every capture and lookup reads it at the start and keeps what it read, so changing the
/// setting (or an index finishing) never splits one operation across two sources.
enum Reference {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var provider: ReferenceProvider = ECDictProvider()
    /// The provider an operation pinned for itself; its tasks inherit it.
    @TaskLocal private static var pinnedProvider: ReferenceProvider?

    /// The source setting (and Apple's index being ready) decide this; operations that must stay on one source read
    /// it once through `pin`.
    static var selected: ReferenceProvider {
        get { lock.lock(); defer { lock.unlock() }; return provider }
        set { lock.lock(); provider = newValue; lock.unlock() }
    }

    static var current: ReferenceProvider { pinnedProvider ?? selected }

    /// Runs `body` on one source: work it starts (tasks included) keeps using `provider` even if the setting changes.
    /// A detached task starts clean, so work handed to one pins again inside it.
    static func pin<T>(_ provider: ReferenceProvider = Reference.current, _ body: () throws -> T) rethrows -> T {
        try $pinnedProvider.withValue(provider, operation: body)
    }

    static func pinned<T>(_ provider: ReferenceProvider = Reference.current, _ body: () async throws -> T) async rethrows -> T {
        try await $pinnedProvider.withValue(provider, operation: body)
    }

    /// `Reference.current.isWord`, as a default argument for the capture code that takes the check as a parameter.
    static func isWord(_ word: String) -> Bool { current.isWord(word) }
}
