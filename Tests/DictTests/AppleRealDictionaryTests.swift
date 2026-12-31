import Foundation
import Testing
@testable import Dict

/// The real NOAD and Oxford Chinese Dictionary, where this Mac has them. These pin what the synthetic bundles only
/// imitate: the byte layout, and the lexical decisions on real entries. On a Mac without the dictionaries they are
/// reported as skipped, not passed.
private let realBundles = AppleBundle.locate([AppleBundle.noadIdentifier, AppleBundle.ocdIdentifier])
private let haveRealDictionaries = realBundles.count == 2
private let curatedDatabase = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("data/ecdict.sqlite")

private final class RealIndex: @unchecked Sendable {
    static let shared = RealIndex()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dict-real-\(UUID().uuidString)", isDirectory: true)
    let stats: AppleIndexBuilder.Stats
    let seconds: Double
    let lexicon: AppleLexicon
    let reference: AppleReference

    init() {
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let noad = realBundles[AppleBundle.noadIdentifier]!, ocd = realBundles[AppleBundle.ocdIdentifier]
        let index = folder.appendingPathComponent("index.sqlite")
        let started = Date()
        // Three threads, at background priority: the suite also holds tests of timing, which a build on every core makes late.
        var built: AppleIndexBuilder.Stats?
        DispatchQueue.global(qos: .background).sync { built = try! AppleIndexBuilder.build(noad: noad, ocd: ocd, destination: index, width: 3) }
        stats = built!
        seconds = Date().timeIntervalSince(started)
        lexicon = try! AppleLexicon(url: index, noad: noad, ocd: ocd)
        reference = try! AppleReference(lexicon: lexicon)
    }
}

@Suite(.serialized, .enabled(if: haveRealDictionaries, "NOAD and the Oxford Chinese Dictionary are not downloaded on this Mac"))
struct AppleRealDictionaryTests {
    @Test func theRealLayoutIsReadEndToEnd() {
        let stats = RealIndex.shared.stats
        #expect(stats.unreadableArticles == 0)
        #expect(stats.articles > 100_000, "NOAD has about 111,600 articles")
        #expect(stats.keyRecords > 250_000)
        #expect(stats.ocdForms > 100_000)
        #expect(stats.phrases > 8_000)
        print("real index: \(stats), built in \(RealIndex.shared.seconds) s")
    }

    @Test func everyRealKeyRecordLandsOnAnEntryAndEveryAnchorOnAnElement() throws {
        // `AppleAudit` checks both for the whole of both dictionaries, with the XML parsed.
        for id in [AppleBundle.noadIdentifier, AppleBundle.ocdIdentifier] {
            let report = try DispatchQueue.global(qos: .background).sync { try AppleAudit.audit(realBundles[id]!, width: 3) }
            #expect(report.contains("xml failures 0, framing errors 0"), "\(id): \(report)")
            #expect(report.contains("unresolved addresses 0"), "\(id): \(report)")
            #expect(report.contains("unresolved anchors 0"), "\(id): \(report)")
            #expect(report.contains("(errors 0)"), "\(id): \(report)")
        }
    }

    @Test func theCorpusOfHardWords() {
        let lexicon = RealIndex.shared.lexicon
        func check(_ word: String, own: Bool? = nil, bases: [String] = [], baseless: Bool = false, line: UInt = #line) {
            let r = lexicon.resolution(word)
            #expect(r.known, "\(word) is known")
            if let own { #expect(r.ownStanding == own, "\(word) ownStanding") }
            for base in bases { #expect(r.bases.map(\.title).contains(base), "\(word) → \(base); got \(r.bases.map(\.title))") }
            if baseless { #expect(r.bases.isEmpty, "\(word) has no base; got \(r.bases.map(\.title))") }
        }
        check("allowing", own: false, bases: ["allow"])
        check("allowed", own: false, bases: ["allow"])
        check("running", bases: ["run"])
        check("sophisticated", own: true, bases: ["sophisticate"])
        check("saw", own: true, bases: ["see"])
        check("left", own: true, bases: ["leave"])
        check("axes", own: false, bases: ["axis", "axe", "ax"])
        check("children", own: false, bases: ["child"])
        check("mice", own: false, bases: ["mouse"])
        check("went", own: false, bases: ["go"])
        check("gone", bases: ["go"])
        check("sophisticatedly", own: true, baseless: true)
        check("abbotships", own: false, bases: ["abbotship"])
        check("democratising", own: false, bases: ["democratize"])
        check("democratise", own: true)
        check("dumbwaiter", own: true)
        check("may", own: true)
        check("May", own: true)
        check("better", own: true, bases: ["good", "well"])
        check("Čapek")
        check("capek")
        check("record", own: true)
        check("café", own: true)
        check("cafe", own: true)
        check("ran", own: false, bases: ["run"])
        check("does", bases: ["do"])
        check("leaves", bases: ["leaf", "leave"])
        // Exactly these bases, no more: a word that only looks like a base plus an ending has none.
        for word in ["seed", "bed", "offer", "fine", "quickly", "sing"] {
            let r = lexicon.resolution(word)
            #expect(r.bases.isEmpty, "\(word) has no base; got \(r.bases.map(\.title))")
        }
        #expect(lexicon.resolution("rules").bases.map(\.title) == ["rule"])
        #expect(lexicon.resolution("went").bases.map(\.title) == ["go"])
        #expect(lexicon.resolution("children").bases.map(\.title) == ["child"])
        #expect(lexicon.hasPhrase("grade crossing") && lexicon.hasPhrase("flesh wound") && !lexicon.hasPhrase("flesh"))
        #expect(lexicon.isWord("etc") && lexicon.isWord("ibid") && lexicon.isWord("Thurs"))
        #expect(lexicon.isWord("well-known") && lexicon.isWord("Well-Known"))
        #expect(lexicon.isWord("don't") && lexicon.isWord("don’t"))
        #expect(!lexicon.isWord("zzyzx") && !lexicon.isWord("asdfgh") && !lexicon.isWord(""))
    }

    @Test @MainActor func realPhrasesAreFoundByTheirWordsAndMatchedInSentences() throws {
        let reference = RealIndex.shared.reference
        let lexicon = RealIndex.shared.lexicon
        #expect(lexicon.hasPhrase("break the ice"))
        #expect(lexicon.phraseTemplates(containing: ["ice"]).contains("break the ice"))
        #expect(lexicon.phraseTemplates(containing: ["behalf"]).contains("on behalf of"))
        let account = lexicon.phraseTemplates(containing: ["account"])
        #expect(account.contains("take something into account"), "got \(account.prefix(10))")

        for (sentence, word, expected) in [
            ("They took the extra cost into account before deciding.", "account", "take something into account"),
            ("It was hard to break the ice at the party.", "ice", "break the ice"),
            ("She spoke on behalf of the whole team.", "behalf", "on behalf of"),
        ] {
            let tokens = PhraseFinder.tokens(sentence) { reference.lookup($0)?.baseForms ?? [] }
            let target = try #require(PhraseFinder.index(of: (sentence as NSString).range(of: word), in: tokens))
            let matching = lexicon.phraseTemplates(containing: tokens[target].forms).filter { PhraseFinder.matches($0, tokens: tokens, target: target) }
            #expect(matching.contains(expected), "\(sentence): \(matching)")
        }
        // The same words used literally are no phrase.
        let literal = "Check the bank account balance."
        let tokens = PhraseFinder.tokens(literal)
        let target = try #require(PhraseFinder.index(of: (literal as NSString).range(of: "account"), in: tokens))
        #expect(!lexicon.phraseTemplates(containing: tokens[target].forms).contains { PhraseFinder.matches($0, tokens: tokens, target: target) })
    }

    @Test @MainActor func realGlossesAreModernAndFreeOfPinyin() {
        let reference = RealIndex.shared.reference
        // The words ECDICT's glosses brought archaic senses for ("stale" = urine, "glance" = a mineral).
        let stale = reference.glosses("stale").joined()
        #expect(stale.contains("不新鲜") && !stale.contains("尿"))
        let glance = reference.glosses("glance").joined()
        #expect(glance.contains("一瞥") && !glance.contains("矿"))
        for word in ["allow", "record", "left", "run", "bank", "sophisticated"] {
            let lines = reference.glosses(word)
            #expect(!lines.isEmpty, "\(word) has glosses")
            for line in lines {
                #expect(!line.contains("zuǒ") && !line.contains("pǎo"), "pinyin in \(word): \(line)")
                #expect(line.range(of: #"^[a-z./]+ \p{Han}"#, options: .regularExpression) != nil, "\(word): \(line)")
            }
        }
        let (entry, lemma) = reference.resolve("allowing")
        #expect(lemma == "allow" && entry?.word == "allow" && entry?.translations.isEmpty == false)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: curatedDatabase.path), "data/ecdict.sqlite is not built here"))
    func theTermsDictAddedAreKnownThoughAppleLacksThem() throws {
        let lexicon = RealIndex.shared.lexicon
        let words = ECDictWords(url: curatedDatabase)
        for term in ["quiet quitting", "plogging", "dark mode", "remote work", "loot box", "vibe check"] {
            #expect(!lexicon.isWord(term), "\(term): Apple lacks it (if this fails, the addition may be dropped)")
            #expect(words.containsCurated(term), "\(term) is one Dict added")
        }
        #expect(words.containsCurated("blockchains"), "an inflection of an addition")
        #expect(!words.containsCurated("record"))
    }

    @Test func lookupsAreFastEnoughForTheCapturePath() {
        let lexicon = RealIndex.shared.lexicon
        let words = ["allowing", "record", "zzyzx", "well-known", "sophisticated", "qwertyuiop", "children", "the", "don't", "naïve"]
        _ = words.map(lexicon.isWord)
        let started = DispatchTime.now().uptimeNanoseconds
        let rounds = 2_000
        for _ in 0 ..< rounds { for word in words { _ = lexicon.isWord(word) } }
        let perCall = Double(DispatchTime.now().uptimeNanoseconds - started) / Double(rounds * words.count) / 1_000
        print("isWord: \(perCall) µs per call (debug build)")
        #expect(perCall < 200, "isWord took \(perCall) µs per call")
    }

    @Test func buildingTakesSecondsNotMinutes() {
        #expect(RealIndex.shared.seconds < 120, "the index took \(RealIndex.shared.seconds) s to build")
    }
}
