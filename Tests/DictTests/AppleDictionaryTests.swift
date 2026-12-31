import Foundation
import Testing
@testable import Dict

/// A scratch folder per test.
private func scratch(_ name: String = #function) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("dict-apple-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let relaxed = AppleIndexBuilder.Expectations(articles: 1, forms: 1, word: nil)

private func builtIndex(in folder: URL) throws -> (lexicon: AppleLexicon, reference: AppleReference, stats: AppleIndexBuilder.Stats) {
    let noad = try SyntheticNOAD.write(to: folder), ocd = try SyntheticOCD.write(to: folder)
    let index = folder.appendingPathComponent("index.sqlite")
    let stats = try AppleIndexBuilder.build(noad: noad, ocd: ocd, destination: index, expecting: relaxed)
    let lexicon = try AppleLexicon(url: index, noad: noad, ocd: ocd)
    return (lexicon, try AppleReference(lexicon: lexicon), stats)
}

// MARK: Reading the container

struct AppleContainerTests {
    @Test func aZlibStreamWithAWrongChecksumIsRefused() throws {
        let payload = Array("the quick brown fox jumps over the lazy dog, the quick brown fox".utf8)
        var stream = SyntheticDictionary.zlib(payload)
        let ok = try stream.withUnsafeBytes { try Zlib.inflate($0, size: payload.count) }
        #expect(ok == payload)
        // Only the Adler-32 differs: the deflate data still inflates to the right length.
        stream[stream.count - 1] ^= 1
        #expect(throws: AppleDictError.self) { try stream.withUnsafeBytes { try Zlib.inflate($0, size: payload.count) } }
    }

    @Test func aStatedLengthThatIsWrongIsRefused() throws {
        let payload = Array(repeating: UInt8(ascii: "a"), count: 500)
        let stream = SyntheticDictionary.zlib(payload)
        #expect(throws: AppleDictError.self) { try stream.withUnsafeBytes { try Zlib.inflate($0, size: 499) } }
        #expect(throws: AppleDictError.self) { try stream.withUnsafeBytes { try Zlib.inflate($0, size: 501) } }
        #expect(try stream.withUnsafeBytes { try Zlib.inflate($0, size: nil) } == payload)
    }

    @Test func bodyChunksAndRecordsAreWalkedAndAddressable() throws {
        let folder = try scratch()
        let bundle = try SyntheticNOAD.write(to: folder)
        let body = try AppleBody(url: bundle.bodyURL)
        let chunks = try body.chunks()
        #expect(chunks.count == (SyntheticNOAD.entries.count + 1) / 2)
        var titles: [String] = []
        for chunk in chunks {
            let raw = try body.inflate(chunk)
            try AppleBody.records(in: raw) { offset, payload in
                let xml = String(decoding: payload, as: UTF8.self)
                titles.append(String(xml.split(separator: "\"")[3]))
                // Random access by (chunk id, offset) lands on the same record.
                let again = try AppleBody.record(in: try body.inflate(body.chunk(id: chunk.id)), at: offset)
                #expect(Array(again) == Array(payload))
            }
        }
        #expect(titles == SyntheticNOAD.entries.map(\.ref))
    }

    @Test func aTruncatedBodyIsRefusedNotGuessed() throws {
        let folder = try scratch()
        let bundle = try SyntheticNOAD.write(to: folder)
        let original = try Data(contentsOf: bundle.bodyURL)
        for cut in [10, 60, 100, original.count - 1, original.count / 2] {
            try original.prefix(cut).write(to: bundle.bodyURL)
            let outcome = Result { try AppleBody(url: bundle.bodyURL).chunks() }
            #expect((try? outcome.get()) == nil, "cut at \(cut)")
        }
    }

    @Test func aChunkWhoseLengthOverrunsTheRegionIsRefused() throws {
        let folder = try scratch()
        let bundle = try SyntheticNOAD.write(to: folder)
        var data = try Data(contentsOf: bundle.bodyURL)
        data.replaceSubrange(96 ..< 100, with: SyntheticDictionary.le32(10_000_000))
        try data.write(to: bundle.bodyURL)
        #expect(throws: AppleDictError.self) { try AppleBody(url: bundle.bodyURL).chunks() }
    }

    @Test(arguments: [5, 6])
    func keyRecordsAreReadWithFiveOrSixFields(fields: Int) throws {
        let folder = try scratch()
        let bundle = try SyntheticNOAD.write(to: folder, fieldCount: fields)
        #expect(bundle.keyFields.count == fields)
        let keyText = try AppleKeyText(url: bundle.keyTextURL, fieldCount: fields)
        var keys: [AppleKeyRecord] = []
        for start in keyText.blockStarts { try keyText.records(inBlockAt: start) { keys.append($0) } }
        #expect(keys.map(\.key).sorted() == SyntheticNOAD.keys.map(\.key).sorted())
        let anchored = keys.filter { $0.anchorID != nil }
        #expect(Set(anchored.compactMap(\.anchorID)) == ["n_go.1", "n_go.2", "n_rule.v", "n_soph.1", "n_ice.1", "n_ice.2", "n_ice.2v", "n_dem.v", "n_abbot.1"])
    }

    @Test func aBundleWithAnUnknownKeyLayoutIsNotUsed() throws {
        let folder = try scratch()
        let bundle = try SyntheticNOAD.write(to: folder)
        let plistURL = bundle.url.appendingPathComponent("Contents/Info.plist")
        var plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil) as! [String: Any]
        var indexes = plist["IDXDictionaryIndexes"] as! [[String: Any]]
        indexes[0]["IDXIndexBigEndian"] = true
        plist["IDXDictionaryIndexes"] = indexes
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: plistURL)
        #expect(AppleBundle(url: bundle.url) == nil)
    }

    @Test func aDamagedKeyBlockIsRefused() throws {
        let folder = try scratch()
        let bundle = try SyntheticNOAD.write(to: folder)
        var data = try Data(contentsOf: bundle.keyTextURL)
        data[72 + 20] ^= 0xFF
        try data.write(to: bundle.keyTextURL)
        let keyText = try AppleKeyText(url: bundle.keyTextURL, fieldCount: 5)
        #expect(throws: AppleDictError.self) { for start in keyText.blockStarts { try keyText.records(inBlockAt: start) { _ in } } }
    }

    @Test func theFingerprintChangesWithAnyFileTheIndexIsBuiltFrom() throws {
        for file in ["Contents/Resources/Body.data", "Contents/Resources/KeyText.data", "Contents/Info.plist"] {
            let folder = try scratch()
            let bundle = try SyntheticNOAD.write(to: folder)
            let before = bundle.fingerprint()
            #expect(before == bundle.fingerprint(), "stable while nothing changes")
            let url = bundle.url.appendingPathComponent(file)
            var data = try Data(contentsOf: url)
            data.append(0)
            try data.write(to: url)
            #expect(bundle.fingerprint() != before, "\(file) changed")
        }
    }

    @Test func theNewestAssetWinsWhenOneDictionaryIsFoundTwice() throws {
        let root = try scratch()
        func asset(_ name: String, content: Int, version: String) throws {
            let assetDir = root.appendingPathComponent("\(name).asset")
            let data = assetDir.appendingPathComponent("AssetData")
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["MobileAssetProperties": ["_ContentVersion": content]], format: .xml, options: 0)
                .write(to: assetDir.appendingPathComponent("Info.plist"))
            try SyntheticDictionary(identifier: AppleBundle.noadIdentifier, version: version, entries: SyntheticNOAD.entries,
                                    keys: SyntheticNOAD.keys).write(to: data, name: "NOAD.dictionary")
        }
        try asset("zzz-old", content: 3, version: "old")
        try asset("aaa-new", content: 7, version: "new")
        let found = AppleBundle.locate([AppleBundle.noadIdentifier], roots: [root.path])
        #expect(found[AppleBundle.noadIdentifier]?.version == "new")
        #expect(AppleBundle.locate([AppleBundle.ocdIdentifier], roots: [root.path]).isEmpty)
    }
}

// MARK: The lexical index

struct AppleLexiconTests {
    private func lexicon() throws -> AppleLexicon { try builtIndex(in: scratch()).lexicon }

    @Test func anEtymologyThatSoundsLikeAnInflectionIsNotOne() throws {
        let allow = try lexicon().resolution("allow")
        #expect(allow.known && allow.ownStanding && allow.bases.isEmpty)
    }

    @Test func aRegularInflectionPointsToItsBase() throws {
        let r = try lexicon().resolution("allowing")
        #expect(r.known && !r.ownStanding)
        #expect(r.bases == [.init(title: "allow", kind: .regular)])
    }

    @Test func anIrregularFormTheDictionaryNamesPointsToItsBase() throws {
        let lexicon = try lexicon()
        for form in ["went", "gone", "goes", "going"] {
            let r = lexicon.resolution(form)
            #expect(r.known && !r.ownStanding, "\(form)")
            #expect(r.bases.first == .init(title: "go", kind: .explicit), "\(form)")
        }
    }

    @Test func aWordThatIsAlsoAnotherWordsFormKeepsItsOwnStanding() throws {
        let lexicon = try lexicon()
        // "saw" is a tool and the past of see; "left" a direction and the past of leave.
        let saw = lexicon.resolution("saw")
        #expect(saw.ownStanding)
        #expect(saw.bases == [.init(title: "see", kind: .redirect)])
        let left = lexicon.resolution("left")
        #expect(left.ownStanding)
        #expect(left.bases == [.init(title: "leave", kind: .redirect)])
        // "sophisticated" has its own entry and is also the -ed form of "sophisticate".
        let sophisticated = lexicon.resolution("sophisticated")
        #expect(sophisticated.ownStanding)
        #expect(sophisticated.bases == [.init(title: "sophisticate", kind: .regular)])
    }

    @Test func aRedirectOnlyArticleIsNotAStandingOfItsOwn() throws {
        // The article "saw 2" only says "past of see": without the tool article, "saw" would be a bare inflection.
        let folder = try scratch()
        var entries = SyntheticNOAD.entries
        entries.remove(at: SyntheticNOAD.index("saw", nth: 0))
        let keys = SyntheticNOAD.keys.filter { $0.entry != SyntheticNOAD.index("saw", nth: 0) }.map { key -> SyntheticDictionary.Key in
            var key = key
            if key.entry > SyntheticNOAD.index("saw", nth: 0) { key.entry -= 1 }
            return key
        }
        let noad = try SyntheticDictionary(identifier: AppleBundle.noadIdentifier, entries: entries, keys: keys).write(to: folder, name: "N.dictionary")
        let index = folder.appendingPathComponent("i.sqlite")
        _ = try AppleIndexBuilder.build(noad: noad, ocd: nil, destination: index, expecting: relaxed)
        let r = try AppleLexicon(url: index, noad: noad, ocd: nil).resolution("saw")
        #expect(r.known && !r.ownStanding)
        #expect(r.bases.map(\.title) == ["see"])
    }

    @Test func aDerivativeIsAWordOfItsOwnAndItsInflectionPointsToIt() throws {
        let lexicon = try lexicon()
        let derivative = lexicon.resolution("sophisticatedly")
        #expect(derivative.known && derivative.ownStanding && derivative.bases.isEmpty)
        let plural = lexicon.resolution("abbotships")
        #expect(plural.known && !plural.ownStanding)
        // The base is the derivative, not the article it is filed under.
        #expect(plural.bases == [.init(title: "abbotship", kind: .regular)])
    }

    @Test func aVariantSpellingAndItsInflectionsAreRecognised() throws {
        let lexicon = try lexicon()
        #expect(lexicon.resolution("democratise").ownStanding)
        let ing = lexicon.resolution("democratising")
        #expect(!ing.ownStanding)
        #expect(ing.bases == [.init(title: "democratize", kind: .regular)])
    }

    @Test func aCompoundWrittenClosedIsTheSameWord() throws {
        let r = try lexicon().resolution("dumbwaiter")
        #expect(r.known && r.ownStanding && r.bases.isEmpty)
    }

    @Test func everyBaseOfAnAmbiguousFormIsKept() throws {
        let r = try lexicon().resolution("axes")
        #expect(r.bases.map(\.title) == ["axis", "ax", "axe"].sorted { a, b in
            // Explicit evidence first, then alphabetical within a kind.
            (a == "axis" ? 0 : 1, a) < (b == "axis" ? 0 : 1, b)
        })
        #expect(r.bases.first == .init(title: "axis", kind: .explicit))
        #expect(!r.ownStanding)
    }

    @Test func aComparativeNeedsAnAdjective() throws {
        // "better" is filed under "bet" too, but a verb has no comparative: no base there.
        let r = try lexicon().resolution("better")
        #expect(r.ownStanding)
        #expect(r.bases.isEmpty)
    }

    @Test func namesAndAbbreviationsAreWordsWithoutBases() throws {
        let lexicon = try lexicon()
        for word in ["Čapek", "capek", "CAPEK", "AAE", "aae"] {
            let r = lexicon.resolution(word)
            #expect(r.known && r.bases.isEmpty, "\(word)")
            #expect(lexicon.isWord(word), "\(word)")
        }
        #expect(lexicon.resolution("AAE").ownStanding, "an abbreviation article has no definition but is not a redirect")
    }

    @Test func aSensesOwnFormMarkedAsAVariantIsStillAnInflectionOfItsHeadword() throws {
        // NOAD writes "(also greater)" on a sense of "great", and "rules" under "rule": forms of the word, not second spellings.
        let lexicon = try lexicon()
        let greater = lexicon.resolution("greater")
        #expect(greater.bases == [.init(title: "great", kind: .regular)])
        #expect(!greater.ownStanding, "it has no article of its own here")
        #expect(lexicon.resolution("rules").bases == [.init(title: "rule", kind: .regular)])
        // A real variant spelling stays one.
        #expect(lexicon.resolution("democratise").ownStanding && lexicon.resolution("democratise").bases.isEmpty)
    }

    @Test func anAbbreviationIsAWordWithoutItsFullStop() throws {
        let lexicon = try lexicon()
        #expect(lexicon.isWord("etc") && lexicon.isWord("etc.") && lexicon.isWord("ETC"))
        #expect(lexicon.resolution("etc").known && lexicon.resolution("etc").ownStanding)
        #expect(!lexicon.isWord("zzy"), "the full stop is only tried, not assumed")
        // Only where the dotted entry is an abbreviation, and not for two letters.
        #expect(lexicon.isWord("ed.") && lexicon.isWord("st."), "the dotted forms are words")
        #expect(!lexicon.isWord("ed") && !lexicon.isWord("st"))
        #expect(!lexicon.isWord("greaterr"))
    }

    @Test func membershipIsCaseDiacriticAndHyphenInsensitive() throws {
        let lexicon = try lexicon()
        #expect(lexicon.isWord("Allowing") && lexicon.isWord("ALLOW"))
        #expect(lexicon.isWord("dumb-waiter") && lexicon.isWord("Dumb Waiter"))
        #expect(lexicon.isWord("čapek") && lexicon.isWord("Capek"))
        #expect(!lexicon.isWord("zzyzx") && !lexicon.isWord("") && !lexicon.isWord("   "))
        #expect(!lexicon.isWord("allow%"))
    }

    @Test func phraseTemplatesAreFoundByAnyOfTheirWords() throws {
        let lexicon = try lexicon()
        #expect(lexicon.phraseTemplates(containing: ["ice"]).contains("break the ice"))
        #expect(lexicon.phraseTemplates(containing: ["break"]).contains("break the ice"))
        let account = lexicon.phraseTemplates(containing: ["account"])
        #expect(account.contains("take something into account"))
        // The variant spelling is a template of its own.
        #expect(account.contains("take into account"))
        // Words too common to find a phrase by are not indexed; a phrasal verb is found by its particle.
        #expect(lexicon.phraseTemplates(containing: ["the"]).isEmpty)
        #expect(lexicon.phraseTemplates(containing: ["on"]).isEmpty)
        #expect(lexicon.phraseTemplates(containing: ["go"]).contains("go on"))
        #expect(lexicon.phraseTemplates(containing: ["zzyzx"]).isEmpty)
    }

    @Test func aPhraseIsAPhraseOnlyWhenTheDictionaryFilesItAsOne() throws {
        let lexicon = try lexicon()
        #expect(lexicon.hasPhrase("break the ice") && lexicon.hasPhrase("Break The Ice"))
        #expect(lexicon.hasPhrase("go on"))
        #expect(!lexicon.hasPhrase("ice"), "a headword is not a phrase")
        #expect(!lexicon.hasPhrase("take into acount"))
    }

    @Test func theChineseSideOnlyAddsEnglishKeys() throws {
        let lexicon = try lexicon()
        #expect(lexicon.isWord("stale"), "a word only the Oxford Chinese Dictionary files is still a word")
        #expect(!lexicon.isWord("pao"), "a pinyin key of a Chinese-to-English article is not")
        #expect(lexicon.ocdAddresses("allow").count == 1)
        #expect(lexicon.ocdAddresses("allowing").isEmpty, "an inflected key finds the base's article through the base")
        #expect(lexicon.ocdAddresses("left").count == 1, "the article that only says \"past of leave\" names a headword, so it is not left's own")
    }

    @Test func theIndexRecordsWhatItWasBuiltFrom() throws {
        let folder = try scratch()
        let built = try builtIndex(in: folder)
        #expect(built.lexicon.meta("noad") == built.lexicon.noad.fingerprint())
        #expect(built.lexicon.meta("complete") == "1")
        #expect(built.stats.articles == SyntheticNOAD.entries.count)
        #expect(built.stats.keyRecords == SyntheticNOAD.keys.count)
        #expect(built.stats.unreadableArticles == 0)
        #expect(built.lexicon.count("article") == built.stats.articles)
    }
}

// MARK: Building: refusals

struct AppleIndexBuilderTests {
    private func write(entries: [SyntheticDictionary.Entry] = SyntheticNOAD.entries, keys: [SyntheticDictionary.Key] = SyntheticNOAD.keys,
                       to folder: URL) throws -> AppleBundle {
        try SyntheticDictionary(identifier: AppleBundle.noadIdentifier, entries: entries, keys: keys).write(to: folder, name: "N.dictionary")
    }

    @Test func aKeyWhoseAnchorIsNotInItsEntryIsRefused() throws {
        let folder = try scratch()
        var keys = SyntheticNOAD.keys
        keys[keys.firstIndex { $0.key == "go on" }!].anchor = "xpointer(//*[@id='nowhere'])"
        let noad = try write(keys: keys, to: folder)
        #expect(throws: AppleDictError.self) {
            try AppleIndexBuilder.build(noad: noad, ocd: nil, destination: folder.appendingPathComponent("i.sqlite"), expecting: relaxed)
        }
    }

    @Test func anEntryThatIsNotXMLIsRefused() throws {
        let folder = try scratch()
        var entries = SyntheticNOAD.entries
        entries[0].inner = "<span class=\"unclosed\">"
        let noad = try write(entries: entries, to: folder)
        #expect(throws: AppleDictError.self) {
            try AppleIndexBuilder.build(noad: noad, ocd: nil, destination: folder.appendingPathComponent("i.sqlite"), expecting: relaxed)
        }
    }

    @Test func aKeyPointingAtNoEntryIsRefused() throws {
        let folder = try scratch()
        let noad = try write(to: folder)
        // Move a key's offset off every record boundary.
        var data = try Data(contentsOf: noad.keyTextURL)
        let keyText = try AppleKeyText(url: noad.keyTextURL, fieldCount: 5)
        _ = keyText
        // Rebuild the bundle with a key aimed at an offset that is no record's.
        var bad = SyntheticNOAD.keys
        bad.append(.init(key: "stray", entry: 0))
        let strayBundle = try write(keys: bad, to: try scratch())
        data = try Data(contentsOf: strayBundle.keyTextURL)
        // The group for "stray" is the last one; its offset field follows the 8-byte group header and the 2-byte length.
        // Easier and exact: build a one-entry bundle whose key claims a second entry's offset.
        let entries = [SyntheticNOAD.entries[0]]
        let lie = [SyntheticDictionary.Key(key: "allow", entry: 0)]
        let single = try SyntheticDictionary(identifier: AppleBundle.noadIdentifier, entries: entries, keys: lie)
            .write(to: try scratch(), name: "S.dictionary")
        var keyBytes = try Data(contentsOf: single.keyTextURL)
        _ = data
        // Inflate, patch the offset field, recompress.
        let block = try keyBytes.withUnsafeBytes { raw -> [UInt8] in
            let size = raw.le32(72)
            return try Zlib.inflate(UnsafeRawBufferPointer(rebasing: raw[80 ..< 76 + size]), size: nil)
        }
        var patched = block
        patched.replaceSubrange(10 ..< 14, with: SyntheticDictionary.le32(3))
        let stream = SyntheticDictionary.zlib(patched)
        var rebuilt = [UInt8](keyBytes.prefix(72)) + SyntheticDictionary.le32(stream.count + 4) + SyntheticDictionary.le32(0) + stream
        rebuilt += [UInt8](repeating: 0, count: 72 + 8192 - rebuilt.count)
        keyBytes = Data(rebuilt)
        try keyBytes.write(to: single.keyTextURL)
        #expect(throws: AppleDictError.self) {
            try AppleIndexBuilder.build(noad: single, ocd: nil, destination: try scratch().appendingPathComponent("i.sqlite"), expecting: relaxed)
        }
    }

    @Test func aBuildBelowWhatARealDictionaryHoldsIsRefused() throws {
        let folder = try scratch()
        let noad = try write(to: folder)
        #expect(throws: AppleDictError.self) {
            try AppleIndexBuilder.build(noad: noad, ocd: nil, destination: folder.appendingPathComponent("i.sqlite"))
        }
    }

    @Test func aCancelledBuildThrowsCancellation() throws {
        let folder = try scratch()
        let noad = try write(to: folder)
        #expect(throws: CancellationError.self) {
            try AppleIndexBuilder.build(noad: noad, ocd: nil, destination: folder.appendingPathComponent("i.sqlite"),
                                        expecting: relaxed, isCancelled: { true })
        }
    }

    @Test func aFinishedIndexIsOnlyOpenedWhenItIsComplete() throws {
        let folder = try scratch()
        let noad = try write(to: folder)
        let index = folder.appendingPathComponent("i.sqlite")
        _ = try AppleIndexBuilder.build(noad: noad, ocd: nil, destination: index, expecting: relaxed)
        let db = try AppleDB(path: index.path, readOnly: false)
        try db.exec("DELETE FROM meta WHERE key = 'complete'")
        #expect(throws: AppleDictError.self) { try AppleLexicon(url: index, noad: noad, ocd: nil) }
    }
}

// MARK: Chinese glosses

struct AppleGlossTests {
    @Test func glossesAreTheMainSensesOneLinePerPartOfSpeech() throws {
        let reference = try builtIndex(in: scratch()).reference
        #expect(reference.glosses("allow") == ["v. 允许；准许"], "no pinyin, no example translation")
        #expect(reference.glosses("left") == ["n. 左边", "adj. 左边的"], "the redirect-only article adds nothing")
        #expect(reference.glosses("stale") == ["adj. 不新鲜的；陈腐的"])
        #expect(reference.glosses("zzyzx").isEmpty)
        #expect(reference.glosses("sophisticate").isEmpty, "a word the Chinese dictionary lacks has no glosses")
    }

    @Test func aChineseToEnglishArticleGivesNoGlosses() {
        let xml = "<d:entry xmlns:d=\"http://www.apple.com/DTDs/DictionaryService-1.0.rng\" id=\"z_x\" d:title=\"跑\"><span class=\"gramb\"><span class=\"ps\">verb</span><span class=\"trans\">run</span></span></d:entry>"
        #expect(AppleGlossScanner.glosses(in: Data(xml.utf8)) == nil)
    }

    @Test func partsOfSpeechAreAbbreviatedLikeECDICT() {
        #expect(AppleGlossScanner.abbreviation(["transitive verb"]) == "v.")
        #expect(AppleGlossScanner.abbreviation(["noun"]) == "n.")
        #expect(AppleGlossScanner.abbreviation(["adjective", "adverb"]) == "adj./adv.")
        #expect(AppleGlossScanner.abbreviation(["past tense"]) == "past tense")
    }

    @Test func linesAreCappedAndMergedByPartOfSpeech() {
        let many = (1 ... 10).map { "义\($0)" }
        let groups = [AppleGlossScanner.Group(partOfSpeech: "n.", glosses: many),
                      .init(partOfSpeech: "n.", glosses: ["义1", "义11"]), .init(partOfSpeech: "v.", glosses: ["动"])]
        let lines = AppleGlossScanner.lines(groups, perGroup: 3)
        #expect(lines == ["n. 义1；义2；义3", "v. 动"])
    }

    @Test func theProviderGivesGlossesOnlyWhenResolving() async throws {
        let reference = try builtIndex(in: scratch()).reference
        await MainActor.run {
            // A cheap lookup per token of a sentence has no glosses; the final entry has them.
            #expect(reference.lookup("allowing")?.translations == [])
            let (entry, lemma) = reference.resolve("allowing")
            #expect(lemma == "allow")
            #expect(entry?.word == "allow")
            #expect(entry?.translations == ["v. 允许；准许"])
        }
    }
}

// MARK: The provider

@MainActor struct AppleReferenceTests {
    private func reference() throws -> AppleReference { try builtIndex(in: scratch()).reference }

    @Test func aBareInflectionResolvesToItsBaseEntry() throws {
        let reference = try reference()
        let (entry, lemma) = reference.resolve("went")
        #expect(lemma == "go")
        #expect(entry?.word == "go")
        #expect(entry?.baseForms == [])
    }

    @Test func aWordWithItsOwnStandingResolvesToItself() throws {
        let reference = try reference()
        for word in ["saw", "left", "sophisticated"] {
            let (entry, lemma) = reference.resolve(word)
            #expect(lemma == nil, "\(word)")
            #expect(entry?.word == word, "\(word)")
            #expect(entry?.isBareInflection == false, "\(word)")
        }
        // The forms it is also a form of stay available to the sentence code.
        #expect(reference.lookup("saw")?.baseForms == ["see"])
        #expect(reference.lookup("left")?.baseForms == ["leave"])
    }

    @Test func anUnknownWordResolvesToNothing() throws {
        let reference = try reference()
        let (entry, lemma) = reference.resolve("zzyzx")
        #expect(entry == nil && lemma == nil)
        #expect(reference.lookup("zzyzx") == nil)
        #expect(!reference.isWord("zzyzx"))
    }

    @Test func thereAreNoBadges() throws {
        let reference = try reference()
        #expect(!reference.providesBadges)
        let entry = reference.resolve("sophisticated").entry
        #expect(entry?.tags == [] && entry?.collinsStars == 0 && entry?.oxford3000 == false)
    }

    @Test func phrasesComeFromTheDictionary() throws {
        let reference = try reference()
        #expect(reference.hasPhrase("break the ice"))
        #expect(reference.phraseTemplates(containing: ["account"]).contains("take something into account"))
    }

    @Test func aPhraseTemplateFromTheDictionaryMatchesTheSentenceThatUsesIt() throws {
        let reference = try reference()
        let sentence = "They took the extra cost into account before deciding."
        let tokens = PhraseFinder.tokens(sentence) { reference.lookup($0)?.baseForms ?? [] }
        let target = try #require(PhraseFinder.index(of: (sentence as NSString).range(of: "account"), in: tokens))
        let templates = reference.phraseTemplates(containing: tokens[target].forms)
        #expect(templates.contains { PhraseFinder.matches($0, tokens: tokens, target: target) })
        let literal = "Check the bank account balance."
        let literalTokens = PhraseFinder.tokens(literal) { reference.lookup($0)?.baseForms ?? [] }
        let literalTarget = try #require(PhraseFinder.index(of: (literal as NSString).range(of: "account"), in: literalTokens))
        #expect(!reference.phraseTemplates(containing: literalTokens[literalTarget].forms)
            .contains { PhraseFinder.matches($0, tokens: literalTokens, target: literalTarget) })
    }
}

// MARK: Found by review: what a regular ending does and does not prove

struct AppleReviewFindingsTests {
    private func lexicon() throws -> AppleLexicon { try builtIndex(in: scratch()).lexicon }

    @Test func aWordThatMerelyLooksLikeABasePlusAnEndingHasNoBase() throws {
        let lexicon = try lexicon()
        // "seed" is not "see" + d, "bed" not "be" + d, "offer" not "off" + er, "quickly" not "quick" + ly (and no -s).
        for word in ["seed", "bed", "offer", "quickly", "quick"] {
            let r = lexicon.resolution(word)
            #expect(r.known && r.ownStanding && r.bases.isEmpty, "\(word): \(r.bases.map(\.title))")
        }
    }

    @Test func anAdverbIsNotAVerbWhichSoNoVerbEndingsApplyToIt() {
        #expect(!AppleMorphology.isRegularInflection("quickies", of: "quickly", pos: ["adverb"]))
        #expect(!AppleMorphology.isRegularInflection("offers", of: "offer", pos: ["adverb"]))
        #expect(AppleMorphology.posWords(["plural noun", "adverb"]) == ["plural", "noun", "adverb"])
        #expect(AppleMorphology.posWords([""]).isEmpty)
    }

    @Test func aSubEntryWithNoPartOfSpeechStillInflects() throws {
        // "take care" is shown without a part of speech; "taking care" is its first word inflected.
        let r = try lexicon().resolution("taking care")
        #expect(r.known && !r.ownStanding)
        #expect(r.bases == [.init(title: "take care", kind: .regular)])
    }

    @Test func aMultiWordTermIsAPhraseWhetherOrNotItIsASubEntry() throws {
        let lexicon = try lexicon()
        #expect(lexicon.hasPhrase("grade crossing"), "a main article of two words")
        #expect(lexicon.hasPhrase("Grade Crossing"))
        #expect(lexicon.hasPhrase("take care") && lexicon.hasPhrase("break the ice"))
        #expect(!lexicon.hasPhrase("quickly") && !lexicon.hasPhrase("grade"), "a single word is a word")
        #expect(!lexicon.hasPhrase("grade crossings"), "an inflected form is not filed as the term")
    }

    // MARK: the reader on damaged input

    @Test func aStreamThatDeclaresGigabytesIsRefusedBeforeAnythingIsAllocated() {
        let stream = SyntheticDictionary.zlib(Array("abc".utf8))
        #expect(throws: AppleDictError.self) { try stream.withUnsafeBytes { try Zlib.inflate($0, size: 0xFFFF_FFFF) } }
    }

    @Test func aHeaderThatNeedsAPresetDictionaryOrABigWindowIsRefused() {
        var stream = SyntheticDictionary.zlib(Array("hello hello hello".utf8))
        let original = stream
        #expect((try? stream.withUnsafeBytes { try Zlib.inflate($0, size: 17) }) != nil)
        stream[0] = 0x78; stream[1] = 0x20 | 0x1  // FDICT set (and the check bits made to divide by 31)
        stream[1] = UInt8((31 - (0x78 << 8 | 0x20) % 31) % 31) | 0x20
        #expect(throws: AppleDictError.self) { try stream.withUnsafeBytes { try Zlib.inflate($0, size: 17) } }
        var window = original
        window[0] = 0x88  // a 64 KB window
        window[1] = UInt8((31 - (0x88 << 8) % 31) % 31)
        #expect(throws: AppleDictError.self) { try window.withUnsafeBytes { try Zlib.inflate($0, size: 17) } }
    }

    @Test func theChecksumIsTheStandardOne() {
        // The published Adler-32 of "Wikipedia" (RFC 1950's algorithm), independent of the fixture's own use of it.
        #expect(Zlib.adler32(Array("Wikipedia".utf8)) == 0x11E6_0398)
        #expect(Zlib.adler32([]) == 1)
        #expect(Zlib.adler32(Array(repeating: 0xFF, count: 100_000)) == 0x149a302c, "a long run exercises the modulo that is taken every 5552 bytes")
    }

    @Test func anAddressFromADamagedIndexIsRefusedNotTrapped() throws {
        let folder = try scratch()
        let body = try AppleBody(url: try SyntheticNOAD.write(to: folder).bodyURL)
        for id in [Int.max, Int.max - 10, Int.max - 64, -1, 0, 31, 1 << 40] {
            #expect(throws: AppleDictError.self) { try body.chunk(id: id) }
        }
        let chunk = try body.chunk(id: body.chunks()[0].id)
        let raw = try body.inflate(chunk)
        for offset in [Int.max, Int.max - 3, raw.count, raw.count - 3, -1] {
            #expect(throws: AppleDictError.self) { try AppleBody.record(in: raw, at: offset) }
        }
    }

    @Test func aChangeOfTheSameSizeWithinASecondChangesTheFingerprint() throws {
        let folder = try scratch()
        let bundle = try SyntheticNOAD.write(to: folder)
        let before = bundle.fingerprint()
        var data = try Data(contentsOf: bundle.keyTextURL)
        data[data.count - 1] ^= 0xFF
        try data.write(to: bundle.keyTextURL)
        #expect(bundle.fingerprint() != before)
    }

    // MARK: the audit checks an anchor in the entry its key addresses

    @Test func theAuditFindsAnAnchorThatIsInAnotherEntryOfTheSameChunk() throws {
        let folder = try scratch()
        let good = try SyntheticNOAD.write(to: folder)
        #expect(try AppleAudit.audit(good).contains("unresolved anchors 0"))
        // "go" and "allow" share chunk 0; the anchor belongs to "go", the key addresses "allow".
        var keys = SyntheticNOAD.keys
        keys.append(.init(key: "bogus", entry: SyntheticNOAD.index("allow"), anchor: "xpointer(//*[@id='n_go.1'])"))
        let bad = try SyntheticDictionary(identifier: AppleBundle.noadIdentifier, entries: SyntheticNOAD.entries, keys: keys)
            .write(to: try scratch(), name: "Bad.dictionary")
        #expect(try AppleAudit.audit(bad).contains("unresolved anchors 1"))
    }
}

// MARK: Found by review: failures reach the manager

struct AppleFailureTests {
    @Test func aDamagedChineseArticleIsReportedNotSwallowed() throws {
        let folder = try scratch()
        var ocdEntries = SyntheticOCD.entries
        ocdEntries[0].inner = "<span class=\"unclosed\">"
        let noad = try SyntheticNOAD.write(to: folder)
        let ocd = try SyntheticDictionary(identifier: AppleBundle.ocdIdentifier, fieldCount: 6, entries: ocdEntries, keys: SyntheticOCD.keys)
            .write(to: folder, name: "OCD.dictionary")
        let index = folder.appendingPathComponent("i.sqlite")
        _ = try AppleIndexBuilder.build(noad: noad, ocd: ocd, destination: index, expecting: relaxed)
        let reference = try AppleReference(lexicon: AppleLexicon(url: index, noad: noad, ocd: ocd))
        let told = Told()
        reference.onFailure = { told.add($0) }
        #expect(reference.glosses("allow").isEmpty)
        #expect(told.count == 1, "told once")
        _ = reference.glosses("allow")
        #expect(told.count == 1, "and only once")
        #expect(reference.glosses("stale") == ["adj. 不新鲜的；陈腐的"], "other articles are unaffected")
    }

    @Test func aDamagedChunkOfTheChineseDictionaryIsReported() throws {
        let folder = try scratch()
        let noad = try SyntheticNOAD.write(to: folder), ocd = try SyntheticOCD.write(to: folder)
        let index = folder.appendingPathComponent("i.sqlite")
        _ = try AppleIndexBuilder.build(noad: noad, ocd: ocd, destination: index, expecting: relaxed)
        // The Chinese dictionary is damaged after the index was made; the index cannot know.
        var body = try Data(contentsOf: ocd.bodyURL)
        body[96 + 12 + 6] ^= 0xFF
        try body.write(to: ocd.bodyURL)
        let reference = try AppleReference(lexicon: AppleLexicon(url: index, noad: noad, ocd: ocd))
        let told = Told()
        reference.onFailure = { told.add($0) }
        #expect(reference.glosses("allow").isEmpty)
        #expect(told.count == 1)
    }

    @Test func anIndexMissingATableIsRefusedWhenOpened() throws {
        let built = try builtIndex(in: scratch())
        let db = try AppleDB(path: built.lexicon.url.path, readOnly: false)
        try db.exec("DROP TABLE form")
        #expect(throws: AppleDictError.self) { try AppleLexicon(url: built.lexicon.url, noad: built.lexicon.noad, ocd: built.lexicon.ocd) }
    }
}

private final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var reasons: [String] = []
    var count: Int { lock.lock(); defer { lock.unlock() }; return reasons.count }
    func add(_ reason: String) { lock.lock(); reasons.append(reason); lock.unlock() }
}

// MARK: Found by review: nesting, growth, cancellation

struct AppleRobustnessTests {
    @Test func aStreamLargerThanTheFirstBufferIsGrownIntoNotRefused() throws {
        // Unknown size, as every key block is: this inflates to far more than the 64 KB the first attempt allows.
        let payload = [UInt8](repeating: UInt8(ascii: "x"), count: 3_000_000)
        let stream = SyntheticDictionary.zlib(payload)
        #expect(stream.count < 10_000)
        let out = try stream.withUnsafeBytes { try Zlib.inflate($0, size: nil) }
        #expect(out.count == payload.count && out == payload)
    }

    @Test func nestedSubEntriesAndBlocksGiveBackTheirOuterOwner() throws {
        let xml = """
        <d:entry xmlns:d="http://www.apple.com/DTDs/DictionaryService-1.0.rng" id="a" d:title="word">
        <span class="sg"><span class="posg"><span class="pos">noun </span></span><span class="df">x</span></span>
        <span class="subEntryBlock t_phrases"><span class="subEntry" id="outer"><span class="l">outer phrase </span>
        <span class="subEntryBlock t_derivatives"><span class="subEntry" id="inner"><span class="l">inner </span></span></span>
        <span class="inf">outers</span><span id="late" class="v">outer variant</span></span></span>
        <span class="subEntry" id="after"><span class="l">after </span></span>
        </d:entry>
        """
        let article = try #require(AppleArticleScanner.scan(Data(xml.utf8), wanted: ["late"]))
        #expect(article.subs.map(\.id) == ["outer", "inner", "after"])
        #expect(article.subs.map(\.kind) == [.phrase, .derivative, .other], "the block's kind ends with the block")
        #expect(article.subs[0].inflections.map(\.form) == ["outers"], "after the inner sub-entry, the outer one is still the owner")
        #expect(article.subs[0].variants.map(\.text) == ["outer variant"])
        #expect(article.anchorOwners["late"] == 0)
        #expect(article.inflections.isEmpty && article.variants.isEmpty)
    }

    @Test func aBuildCancelledPartWayStopsAtTheNextCheck() throws {
        let folder = try scratch()
        let noad = try SyntheticNOAD.write(to: folder)
        let calls = Told()
        #expect(throws: CancellationError.self) {
            try AppleIndexBuilder.build(noad: noad, ocd: nil, destination: folder.appendingPathComponent("i.sqlite"), expecting: relaxed,
                                        isCancelled: { calls.add("check"); return calls.count > 3 })
        }
        #expect(calls.count >= 4)
    }
}

// MARK: Words Dict added to ECDICT, and the two connections

private struct FakeCurated: CuratedWords {
    let entries: [String: ECDictEntry]
    func isWord(_ word: String) -> Bool { entries[word.lowercased()] != nil }
    @MainActor func lookup(_ word: String) -> ECDictEntry? { entries[word.lowercased()] }
}

@MainActor struct AppleCuratedTests {
    private func reference() throws -> AppleReference {
        let lexicon = try builtIndex(in: scratch()).lexicon
        let curated = FakeCurated(entries: [
            "quiet quitting": ECDictEntry(word: "quiet quitting", translations: ["n. 安静辞职"], tags: [], collinsStars: 0, oxford3000: false,
                                          lemma: nil, curated: true),
            "blockchain": ECDictEntry(word: "blockchain", translations: ["n. 区块链"], tags: [], collinsStars: 0, oxford3000: false,
                                      lemma: nil, curated: true),
            "blockchains": ECDictEntry(word: "blockchains", translations: ["blockchain的复数"], tags: [], collinsStars: 0, oxford3000: false,
                                       lemma: "blockchain", baseForms: ["blockchain"]),
            // Apple's English dictionary has "sophisticate", the Chinese one has no gloss for it: this one will do.
            "sophisticate": ECDictEntry(word: "sophisticate", translations: ["n. 老于世故的人"], tags: [], collinsStars: 0, oxford3000: false,
                                        lemma: nil, curated: true),
            // Apple has "allow": its own answer must win over this one.
            "allow": ECDictEntry(word: "allow", translations: ["v. 不应出现"], tags: [], collinsStars: 0, oxford3000: false, lemma: nil, curated: true),
        ])
        return try AppleReference(lexicon: lexicon, curated: curated)
    }

    @Test func aWordDictAddedIsStillAWordAndAPhrase() throws {
        let reference = try reference()
        #expect(reference.isWord("quiet quitting") && reference.isWord("blockchains"))
        #expect(reference.hasPhrase("quiet quitting"))
        #expect(!reference.hasPhrase("blockchain"), "a single word is not a phrase")
        #expect(!reference.isWord("zzyzx"))
    }

    @Test func itKeepsItsOwnGlossAndItsInflectionsLeadBack() throws {
        let reference = try reference()
        #expect(reference.resolve("quiet quitting").entry?.translations == ["n. 安静辞职"])
        let (entry, lemma) = reference.resolve("blockchains")
        #expect(lemma == "blockchain" && entry?.word == "blockchain" && entry?.translations == ["n. 区块链"])
        #expect(reference.lookup("blockchains")?.baseForms == ["blockchain"])
    }

    @Test func aGlossDictWroteFillsInWhereTheChineseDictionaryHasNone() throws {
        let reference = try reference()
        #expect(reference.resolve("sophisticate").entry?.translations == ["n. 老于世故的人"])
        #expect(reference.lookup("sophisticate")?.translations == [], "the cheap per-token lookup reads no glosses at all")
    }

    @Test func appleAnswersFirstForAWordItHas() throws {
        let reference = try reference()
        #expect(reference.resolve("allow").entry?.translations == ["v. 允许；准许"])
    }

    @Test func theCuratedWordsAreThoseDictWroteOrTheirInflections() throws {
        let folder = try scratch()
        let url = folder.appendingPathComponent("ecdict.sqlite")
        let db = try AppleDB(path: url.path, readOnly: false)
        try db.exec("""
            CREATE TABLE ecdict (word TEXT PRIMARY KEY COLLATE NOCASE, translation TEXT, tag TEXT, collins INTEGER, oxford INTEGER,
                                 exchange TEXT, curated INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID;
            INSERT INTO ecdict VALUES ('blockchain', 'n. 区块链', '', 0, 0, 's:blockchains', 1);
            INSERT INTO ecdict VALUES ('blockchains', 'blockchain的复数', '', 0, 0, '0:blockchain/1:s', 0);
            INSERT INTO ecdict VALUES ('record', 'n. 记录', '', 3, 1, 'p:recorded', 0);
            INSERT INTO ecdict VALUES ('recorded', 'record的过去式', '', 0, 0, '0:record/1:p', 0);
            INSERT INTO ecdict VALUES ('orphans', 'orphan的复数', '', 0, 0, '0:orphan/1:s', 0);
            """)
        let words = ECDictWords(url: url)
        #expect(words.containsCurated("blockchain") && words.containsCurated("Blockchains"))
        #expect(!words.containsCurated("record") && !words.containsCurated("recorded"), "ECDICT's own words are not Dict's")
        #expect(!words.containsCurated("orphans") && !words.containsCurated("nothing") && !words.containsCurated(""))
    }
}

struct AppleConcurrencyTests {
    @Test func membershipAndBaseFormsCanBeAskedAtTheSameTime() throws {
        let lexicon = try builtIndex(in: scratch()).lexicon
        let failures = Told()
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for round in 0 ..< 1500 {
                if worker % 2 == 0 {
                    if !lexicon.isWord("allowing") || lexicon.isWord("zzyzx") { failures.add("isWord \(round)") }
                } else {
                    let r = lexicon.resolution("went")
                    if r.bases.first?.title != "go" || r.ownStanding { failures.add("resolution \(round)") }
                    if lexicon.phraseTemplates(containing: ["ice"]).isEmpty { failures.add("templates \(round)") }
                }
            }
        }
        #expect(failures.count == 0)
    }
}
