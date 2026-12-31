import Foundation
import Testing
@testable import Dict

/// Words read in a sentence in a form the dictionary doesn't list as such: a plural run-on, a verb's -ed form
/// with an adjective entry, a sense whose reading the dictionary gives with the sense.
struct InflectedPronunciationTests {
    static func collegiate(_ json: String, query: String) throws -> MWEntry {
        guard case let .found(entry) = try MWAPI.parse(Data(json.utf8), reference: .collegiate, query: query) else { throw MWError.invalidWord }
        return entry
    }

    @Test func aPluralRunOnPlaysItsOwnReading() throws {
        // Real deposit: "depositor" is a run-on with its own recording; the sentence has "depositors".
        let entry = try Self.collegiate(#"""
        [{"meta":{"id":"deposit:1"},"hwi":{"hw":"de*pos*it","prs":[{"mw":"di-ˈpä-zət","sound":{"audio":"deposi01"}}]},"fl":"verb",
          "uros":[{"ure":"de*pos*i*tor","fl":"noun","prs":[{"mw":"di-ˈpä-zə-tər","sound":{"audio":"deposi04"}},{"mw":"-ˈpäz-tər"}]}],
          "shortdef":["to place for safekeeping"]}]
        """#, query: "depositors")
        #expect(entry.derivedWord == "depositors")
        #expect(entry.prons.map(\.headword) == ["depositor"])
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "depositors", selectedPartOfSpeech: "n.",
                                            derivedFrom: entry.headword)?.audioURL?.lastPathComponent == "deposi04.mp3")
    }

    @Test func aVerbsRegularEdFormIsSaidAsItsAdjective() throws {
        // Real inflated: the adjective has a recording; "get inflated away" uses the verb. inflated:2 only points to
        // inflate and is not said as the adjective before it.
        let entry = try Self.collegiate(#"""
        [{"meta":{"id":"inflated:1"},"hwi":{"hw":"in*flat*ed","prs":[{"mw":"in-ˈflā-təd","sound":{"audio":"inflated_1"}}]},"fl":"adjective"},
         {"meta":{"id":"inflated:2"},"hwi":{"hw":"inflated"},"cxs":[{"cxl":"past tense and past participle of","cxtis":[{"cxt":"inflate"}]}]},
         {"meta":{"id":"inflate"},"hwi":{"hw":"in*flate","prs":[{"mw":"in-ˈflāt","sound":{"audio":"inflat02"}}]},"fl":"verb",
          "ins":[{"if":"in*flat*ed"},{"if":"in*flat*ing"}]}]
        """#, query: "inflated")
        #expect(entry.baseReadings == ["in-ˈflāt"])
        #expect(entry.formOf == "inflate")
        #expect(entry.prons.map { $0.entryIDs.sorted() } == [["collegiate:inflated:1"]])
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "inflated", selectedPartOfSpeech: "v.",
                                            baseReadings: entry.baseReadings)?.audioURL?.lastPathComponent == "inflated_1.mp3")
        // Without the verb's reading to check the adjective's against, it waits.
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "inflated", selectedPartOfSpeech: "v.") == nil)
    }

    @Test func aNounOfAnotherVerbIsNotTheFormsReading() throws {
        // Real putting: put's present participle, and putt's (golf); the response's noun is golf's ˈpə-tiŋ.
        let entry = try Self.collegiate(#"""
        [{"meta":{"id":"putting:1"},"hwi":{"hw":"putting"},"cxs":[{"cxl":"present participle of","cxtis":[{"cxt":"put:1"}]}]},
         {"meta":{"id":"putting:2"},"hwi":{"hw":"put*ting","prs":[{"mw":"ˈpə-tiŋ","sound":{"audio":"putting01"}}]},"fl":"noun"},
         {"meta":{"id":"putting:3"},"hwi":{"hw":"putting"},"cxs":[{"cxl":"present participle of","cxtis":[{"cxt":"putt"}]}]},
         {"meta":{"id":"put:1"},"hwi":{"hw":"put","prs":[{"mw":"ˈpu̇t","sound":{"audio":"put00001"}}]},"fl":"verb"},
         {"meta":{"id":"putt"},"hwi":{"hw":"putt","prs":[{"mw":"ˈpət","sound":{"audio":"putt0001"}}]},"fl":"verb"}]
        """#, query: "putting")
        #expect(Set(entry.baseReadings) == ["ˈpu̇t", "ˈpət"])
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "putting", selectedPartOfSpeech: "v.",
                                            baseReadings: entry.baseReadings) == nil)
        // Had it been only putt's, golf's noun would be the form's reading.
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "putting", selectedPartOfSpeech: "v.",
                                            baseReadings: ["ˈpət"])?.audioURL?.lastPathComponent == "putting01.mp3")
    }

    @Test func aVerbListingTheFormAmongItsStemsIsItsBase() throws {
        // printing has its own noun and no pointer; print lists it among its stems.
        let entry = try Self.collegiate(#"""
        [{"meta":{"id":"printing","stems":["printing","printings"]},"hwi":{"hw":"print*ing","prs":[{"mw":"ˈprin-tiŋ","sound":{"audio":"printi01"}}]},"fl":"noun"},
         {"meta":{"id":"print:2","stems":["print","printed","printing","prints"]},"hwi":{"hw":"print","prs":[{"mw":"ˈprint","sound":{"audio":"print001"}}]},"fl":"verb"}]
        """#, query: "printing")
        #expect(entry.baseReadings == ["ˈprint"])
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "printing", selectedPartOfSpeech: "v.",
                                            baseReadings: entry.baseReadings)?.audioURL?.lastPathComponent == "printi01.mp3")
    }

    @Test func aPointerIsNotSaidAsTheAdjectiveBeforeIt() throws {
        // learned:2, "past tense and past participle of learn", is lərnd, not the adjective's ˈlər-nəd.
        let entry = try Self.collegiate(#"""
        [{"meta":{"id":"learned:1"},"hwi":{"hw":"learn*ed","prs":[{"mw":"ˈlər-nəd","sound":{"audio":"learne01"}}]},"fl":"adjective"},
         {"meta":{"id":"learned:2"},"hwi":{"hw":"learned"},"cxs":[{"cxl":"past tense and past participle of","cxtis":[{"cxt":"learn"}]}]},
         {"meta":{"id":"learn"},"hwi":{"hw":"learn","prs":[{"mw":"ˈlərn","sound":{"audio":"learn001"}}]},"fl":"verb",
          "ins":[{"if":"learned"},{"if":"learn*ing"}]}]
        """#, query: "learned")
        #expect(entry.prons.flatMap(\.entryIDs) == ["collegiate:learned:1"])
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "learned", selectedPartOfSpeech: "v.",
                                            baseReadings: entry.baseReadings) == nil)
    }

    @Test(arguments: [
        ("inflated", "in-ˈflā-təd", "in-ˈflāt", true), ("advanced", "əd-ˈvan(t)st", "əd-ˈvan(t)s", true),
        ("breaking", "ˈbrā-kiŋ", "ˈbrāk", true), ("limited", "ˈli-mə-təd", "ˈli-mət", true), ("inflated", "ɪnˈfleɪtɪd", "ɪnˈfleɪt", true),
        ("learned", "ˈlər-nəd", "ˈlərn", false), ("blessed", "ˈble-səd", "ˈbles", false), ("putting", "ˈpə-tiŋ", "ˈpu̇t", false),
    ]) func whetherAReadingIsTheBaseWithTheRegularEnding(word: String, reading: String, base: String, says: Bool) {
        #expect(Pronunciation.saysRegularEnding(of: word, in: reading, bases: [base]) == says)
    }

    @Test func aNamesakeIsNotTheLowercaseWord() throws {
        // Real banks: a pointer to bank's verbs, then Sir Joseph Banks.
        let entry = try Self.collegiate(#"""
        [{"meta":{"id":"banks"},"hwi":{"hw":"banks"},"cxs":[{"cxl":"present tense third-person singular of","cxtis":[{"cxt":"bank:2"},{"cxt":"bank:4"}]}]},
         {"meta":{"id":"Banks:b"},"hwi":{"hw":"Banks","prs":[{"mw":"ˈbaŋ(k)s","sound":{"audio":"gg1banks"}}]},"fl":"biographical name"},
         {"meta":{"id":"bank:1"},"hwi":{"hw":"bank","prs":[{"mw":"ˈbaŋk","sound":{"audio":"bank0001"}}]},"fl":"noun"}]
        """#, query: "banks")
        #expect(entry.prons.isEmpty)
        #expect(entry.formOf == "bank")
        // Capitalized, it is the name.
        let name = try Self.collegiate(#"""
        [{"meta":{"id":"Banks:b"},"hwi":{"hw":"Banks","prs":[{"mw":"ˈbaŋ(k)s","sound":{"audio":"gg1banks"}}]},"fl":"biographical name"}]
        """#, query: "Banks")
        #expect(name.prons.count == 1)
    }

    @Test func theTaggersPartOfSpeechYieldsToNamesAndAdjectives() {
        let germany = Pronunciation(headword: "Germany", partOfSpeech: "geographical name", transcription: "ˈjər-mə-nē",
                                    audioURL: URL(string: "https://x/germany.mp3"), entryIDs: ["collegiate:Germany"])
        #expect(Pronunciation.beforeContext([germany], selectedWord: "Germany", selectedPartOfSpeech: "n.")?.id == germany.id)
        let greater = Pronunciation(headword: "greater", partOfSpeech: "adjective", transcription: "ˈgrā-tər",
                                    audioURL: URL(string: "https://x/greater.mp3"), entryIDs: ["collegiate:greater"])
        #expect(Pronunciation.beforeContext([greater], selectedWord: "greater", selectedPartOfSpeech: "adv.")?.id == greater.id)
        // A noun in front of a noun is tagged an adjective: MW lists Mexican (peso) only as a noun, said the same.
        let mexican = Pronunciation(headword: "Mexican", partOfSpeech: "noun", transcription: "ˈmek-si-kən",
                                    audioURL: URL(string: "https://x/mexica01.mp3"), entryIDs: ["collegiate:Mexican"])
        #expect(Pronunciation.beforeContext([mexican], selectedWord: "Mexican", selectedPartOfSpeech: "adj.")?.id == mexican.id)
        // A noun's recording for a verb still waits.
        let noun = Pronunciation(headword: "x", partOfSpeech: "noun", transcription: "ˈx", audioURL: URL(string: "https://x/x.mp3"),
                                 entryIDs: ["collegiate:x"])
        #expect(Pronunciation.beforeContext([noun], selectedWord: "x", selectedPartOfSpeech: "v.") == nil)
    }

    @Test func anUnrecordedMainReadingGivesWayToTheEntrysRecordedOne() {
        // Real could: kəd first, without a recording; ˈku̇d recorded.
        let weak = Pronunciation(headword: "could", partOfSpeech: "verb", transcription: "kəd", audioURL: nil, entryIDs: ["collegiate:could"])
        let strong = Pronunciation(headword: "could", partOfSpeech: "verb", transcription: "ˈku̇d", audioURL: URL(string: "https://x/could.mp3"),
                                   entryIDs: ["collegiate:could"])
        #expect(Pronunciation.beforeContext([weak, strong], selectedWord: "could", selectedPartOfSpeech: "v.")?.id == strong.id)
    }

    @Test func anAlsoLabelIsAVariantEvenForSomeSenses() {
        // Real offset: ȯf-ˈset, "transitive senses are also".
        let main = Pronunciation(headword: "offset", partOfSpeech: "verb", transcription: "ˈȯf-ˌset", audioURL: URL(string: "https://x/offset.mp3"),
                                 entryIDs: ["collegiate:offset:2"])
        let also = Pronunciation(headword: "offset", partOfSpeech: "verb", transcription: "ȯf-ˈset", audioURL: nil,
                                 entryIDs: ["collegiate:offset:2"], usageLabel: "transitive senses are also")
        #expect(Pronunciation.beforeContext([main, also], selectedWord: "offset", selectedPartOfSpeech: "v.")?.id == main.id)
    }

    @Test func aSenseLabeledReadingIsSettledByTheSensesOwn() throws {
        // Real contract: Collegiate labels its two verb readings by sense; Learner's gives the verb kənˈtrækt and one
        // sense its own ˈkɑːnˌtrækt.
        let entry = try Self.collegiate(#"""
        [{"meta":{"id":"contract:1"},"hwi":{"hw":"con*tract","prs":[{"mw":"ˈkän-ˌtrakt","sound":{"audio":"contra11"}}]},"fl":"noun"},
         {"meta":{"id":"contract:2"},"hwi":{"hw":"contract","prs":[
           {"l":"transitive verb sense 2a and intransitive verb sense 1 usually","mw":"ˈkän-ˌtrakt","sound":{"audio":"contra11"}},
           {"l":"other senses usually","mw":"kən-ˈtrakt","sound":{"audio":"contra12"}}]},"fl":"verb"}]
        """#, query: "contracts")
        let learners = try #require(try JSONSerialization.jsonObject(with: Data(#"""
        [{"meta":{"id":"contract:2"},"hwi":{"hw":"contract","prs":[{"ipa":"kənˈtrækt","sound":{"audio":"contra11"}}]},"fl":"verb",
          "def":[{"sseq":[[["sense",{"sn":"1","dt":[["text","to become smaller"]]}]],
                          [["sense",{"sn":"2","prs":[{"ipa":"ˈkɑːnˌtrækt"}],"dt":[["text","to agree to (a marriage, an alliance, etc.)"]]}]]]}]}]
        """#.utf8)) as? [[String: Any]])
        let senses = MWSenses.senses(in: learners, source: "MW Learner's", reference: .learners)
        #expect(senses.map(\.reading) == ["kənˈtrækt", "ˈkɑːnˌtrækt"])
        try #require(senses.count == 2)
        #expect(Pronunciation.inContext(entry.prons, sense: senses[0])?.audioURL?.lastPathComponent == "contra12.mp3")
        #expect(Pronunciation.inContext(entry.prons, sense: senses[1])?.audioURL?.lastPathComponent == "contra11.mp3")
        // Without the sense's own reading, it still waits.
        var unsaid = senses[0]
        unsaid.reading = nil
        #expect(Pronunciation.inContext(entry.prons, sense: unsaid) == nil)
    }

    @Test func anAlsoVariantDoesNotHideTheMainReading() throws {
        // Real siege: the noun's "also" ˈsēzh has no recording; "a state of siege" has no dictionary sense.
        let entry = try Self.collegiate(#"""
        [{"meta":{"id":"siege:1"},"hwi":{"hw":"siege","prs":[{"mw":"ˈsēj","sound":{"audio":"siege001"}},{"l":"also","mw":"ˈsēzh"}]},"fl":"noun"},
         {"meta":{"id":"siege:2"},"hwi":{"hw":"siege","prs":[{"mw":"ˈsēj","sound":{"audio":"siege001"}}]},"fl":"verb"}]
        """#, query: "siege")
        #expect(Pronunciation.beforeContext(entry.prons, selectedWord: "siege", selectedPartOfSpeech: "n.")?
            .audioURL?.lastPathComponent == "siege001.mp3")
    }

    @Test @MainActor func learnersIPAGoesOnlyToTheSameWord() throws {
        // Real breaking: Learner's answers with break; its ˈbreɪk is not breaking's.
        let collegiate = MWResult.found(MWEntry(headword: "breaking", prons: [
            Pronunciation(headword: "breaking", partOfSpeech: "noun", transcription: "ˈbrā-kiŋ", audioURL: URL(string: "https://x/breaking.mp3"))],
            definitions: []))
        let learners = MWResult.found(MWEntry(headword: "break", prons: [
            Pronunciation(headword: "break", partOfSpeech: "noun", transcription: "", ipa: "ˈbreɪk", audioURL: URL(string: "https://x/break001.mp3"))],
            definitions: []))
        guard case let .found(merged) = try MerriamWebster.merge(collegiate: .success(collegiate), learners: .success(learners)) else {
            Issue.record("Missing breaking"); return
        }
        #expect(try #require(merged.prons.first).ipa == nil)
        // The same word in the same part of speech, recorded under another file name, still gets it.
        let own = MWResult.found(MWEntry(headword: "breaking", prons: [
            Pronunciation(headword: "breaking", partOfSpeech: "noun", transcription: "", ipa: "ˈbreɪkɪŋ", audioURL: URL(string: "https://x/other.mp3"))],
            definitions: []))
        guard case let .found(same) = try MerriamWebster.merge(collegiate: .success(collegiate), learners: .success(own)) else {
            Issue.record("Missing breaking"); return
        }
        #expect(try #require(same.prons.first).ipa == "ˈbreɪkɪŋ")
    }

    @Test(arguments: [("ˈkän-ˌtrakt", 0), ("kən-ˈtrakt", 1), ("kənˈtrækt", 1), ("ˈkɑːnˌtrækt", 0), ("ˌre-kər-ˈdā-shən", 2), ("ˈpəl", 0)])
    func whichSyllableIsStressed(reading: String, syllable: Int) {
        #expect(Pronunciation.stressedSyllable(reading) == syllable)
    }

    @Test func anotherFormDoesNotTakeItsBasesRows() {
        // "does" is dəz, not do's ˈdü; only a derived word's plural is its run-on's reading.
        let doRow = Pronunciation(headword: "do", partOfSpeech: "verb", transcription: "ˈdü", audioURL: URL(string: "https://x/do.mp3"),
                                  entryIDs: ["collegiate:do:1"])
        #expect(Pronunciation.beforeContext([doRow], selectedWord: "does", selectedPartOfSpeech: "v.") == nil)
    }

    @Test(arguments: [true, false]) @MainActor
    func theReadersPickPlaysWhatTheModelLeftInDoubt(nothingFits: Bool) async throws {
        // lead: ˈled the metal, ˈlēd to guide; the model finds nothing that fits, or is unsure.
        let metal = Sense(id: "learners:lead:2#1", source: "MW Learner's", headword: "lead", partOfSpeech: "n.",
                          text: "a heavy, soft, gray metal", example: nil, labels: [], isPhrase: false)
        let guide = Sense(id: "learners:lead:1#1", source: "MW Learner's", headword: "lead", partOfSpeech: "v.",
                          text: "to guide someone to a place", example: nil, labels: [], isPhrase: false)
        let entry = MWEntry(headword: "lead", prons: [
            Pronunciation(headword: "lead", partOfSpeech: "verb", transcription: "ˈlēd", audioURL: URL(string: "https://x/lead01.mp3"),
                          entryIDs: ["collegiate:lead:1"]),
            Pronunciation(headword: "lead", partOfSpeech: "noun", transcription: "ˈled", audioURL: URL(string: "https://x/lead02.mp3"),
                          entryIDs: ["collegiate:lead:2"])], definitions: [])
        let played = Recorder(), spoken = Recorder()
        let model = LookupModel()
        model.services = LookupServices(dictionary: { _ in .found(entry) },
            transports: .fake(structured: { _, _ in
                ["status": nothingFits ? "no_fit" : "ambiguous", "chosen": 0, "meaning_zh": "铅", "sentence_zh": "管子里有铅。"]
            }), gather: { _, _ in ([guide, metal], nil, [], nil, ["lead"]) },
            autoPlay: { true }, playWord: { played.add($0.absoluteString) }, speakWord: { spoken.add($0) })
        defer { model.cancel() }
        model.lookup("lead", context: SentenceContext.locating("lead", in: "The old pipes still had lead in them."))
        #expect(await eventually { spoken.all == ["lead"] })
        #expect(played.all.isEmpty && !model.synthesizedIsContextReading)
        model.choose(metal)
        #expect(await eventually { played.all == ["https://x/lead02.mp3"] })
    }
}
