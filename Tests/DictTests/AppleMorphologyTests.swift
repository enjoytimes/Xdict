import Foundation
import Testing
@testable import Dict

struct AppleMorphologyTests {
    @Test(arguments: [
        ("Well-Known", "well known"), ("Čapek", "čapek"), ("don’t", "don't"), ("  two   words ", "two words"),
        ("anti–war", "anti war"), ("ﬁnd", "find"),
    ])
    func keysAreFiledByTheirNormalizedSpelling(raw: String, filed: String) {
        #expect(AppleMorphology.normalize(raw) == filed)
    }

    @Test func diacriticsFoldOnlyOnRequest() {
        #expect(AppleMorphology.folded("café") == "cafe")
        #expect(AppleMorphology.normalize("Café") == "café")
    }

    @Test(arguments: [
        ("allows", "allow"), ("allowed", "allow"), ("allowing", "allow"), ("running", "run"), ("runs", "run"),
        ("stopped", "stop"), ("bigger", "big"), ("biggest", "big"), ("carries", "carry"), ("carried", "carry"),
        ("carrying", "carry"), ("makes", "make"), ("made", "make") /* irregular: not regular */, ("axes", "axe"), ("axes", "ax"),
        ("boxes", "box"), ("wishes", "wish"), ("potatoes", "potato"), ("leaves", "leaf"), ("knives", "knife"), ("dying", "die"),
        ("happier", "happy"), ("happiest", "happy"), ("nicer", "nice"), ("nicest", "nice"), ("picnicking", "picnic"),
        ("takes care", "take care"), ("taking care", "take care"), ("abbotships", "abbotship"), ("democratising", "democratise"),
        ("sophisticated", "sophisticate"), ("saws", "saw"),
        ("wedding planners", "wedding planner"), ("reemerging", "re emerge"), ("badmouthed", "bad mouth"), ("stageplays", "stage play"),
        ("re named", "rename"), ("billygoats", "billy goat"), ("ticket offices", "ticket office"),
    ])
    func regularInflectionsAreRecognised(form: String, base: String) {
        // "made"/"make" is the one pair here that is not regular.
        #expect(AppleMorphology.isRegularInflection(form, of: base) == (form != "made"))
    }

    @Test(arguments: [
        ("went", "go"), ("children", "child"), ("mice", "mouse"), ("saw", "see"), ("allow", "allow"),
        ("allowance", "allow"), ("dumbwaiter", "dumb waiter"), ("arytenoid cartilage", "arytenoid"), ("a", ""), ("", "a"),
        ("takes care of", "take care"), ("planner wedding", "wedding planner"), ("great horned owl", "great horned owl"),
    ])
    func irregularFormsAndAliasesAreNot(form: String, base: String) {
        #expect(!AppleMorphology.isRegularInflection(form, of: base))
    }

    @Test(arguments: [
        ("past of see 1 ", "past"), ("past and past participle of leave 1 ", "past and past participle"),
        ("plural form of person", "plural form"), ("archaic past tense of eat", "past tense"),
        ("third person singular present of be", "third person singular present"), ("comparative of good", "comparative"),
        ("present participle of run", "present participle"),
    ])
    func inflectionRedirectsAreRecognised(text: String, label: String) {
        #expect(AppleMorphology.inflectionRedirectLabel(text) == label)
    }

    @Test func aLabelIsReadWordByWordNotBySubstring() {
        // "adverb" is not a verb, "pronoun" is not a noun.
        #expect(!AppleMorphology.isRegularInflection("fasted", of: "fast", pos: ["adverb"]))
        #expect(!AppleMorphology.isRegularInflection("fasting", of: "fast", pos: ["adverb"]))
        #expect(!AppleMorphology.isRegularInflection("its", of: "it", pos: ["pronoun"]))
        #expect(AppleMorphology.isRegularInflection("fasted", of: "fast", pos: ["verb", "adverb"]))
        #expect(AppleMorphology.isRegularInflection("williams", of: "william", pos: ["proper noun"]))
    }

    @Test func theHeadwordsPartOfSpeechDecidesWhichEndingsApply() {
        #expect(!AppleMorphology.isRegularInflection("better", of: "bet", pos: ["verb"]))
        #expect(AppleMorphology.isRegularInflection("bigger", of: "big", pos: ["adjective"]))
        #expect(!AppleMorphology.isRegularInflection("bigging", of: "big", pos: ["adjective"]))
        #expect(AppleMorphology.isRegularInflection("walking", of: "walk", pos: ["verb", "noun"]))
        #expect(!AppleMorphology.isRegularInflection("walking", of: "walk", pos: ["noun"]))
        #expect(AppleMorphology.isRegularInflection("walks", of: "walk", pos: ["noun"]))
        #expect(!AppleMorphology.isRegularInflection("happier", of: "happy", pos: ["noun"]))
    }

    @Test(arguments: ["variant of bettor", "short for abbreviation", "another term for AAE", "see allocate", "informal term for dog",
                      "a past of the town"])
    func otherCrossReferencesAreNotInflections(text: String) {
        #expect(AppleMorphology.inflectionRedirectLabel(text) == nil)
    }

    @Test(arguments: [
        ("agreeing", "agree"), ("agreed", "agree"),
        ("dyeing", "dye"), ("dyed", "dye"),
        ("hoeing", "hoe"), ("hoed", "hoe"),
        ("tiptoeing", "tiptoe"), ("tiptoed", "tiptoe"),
    ])
    func doubleVowelOrYOEVerbsKeepFinalEBeforeIng(form: String, base: String) {
        #expect(AppleMorphology.isRegularInflection(form, of: base))
    }

    @Test(arguments: [
        ("agring", "agree"),
        ("dying", "dye"),
        ("hoing", "hoe"),
        ("tiptoing", "tiptoe"),
    ])
    func doubleVowelOrYOEVerbsDoNotDropEBeforeIng(form: String, base: String) {
        #expect(!AppleMorphology.isRegularInflection(form, of: base))
    }

    @Test(arguments: [
        ("quitting", "quit"), ("quitted", "quit"),
        ("equipped", "equip"), ("equipping", "equip"),
        ("acquitted", "acquit"), ("acquitting", "acquit"),
        ("squatted", "squat"), ("squatting", "squat"),
    ])
    func quActsAsConsonantForFinalConsonantDoubling(form: String, base: String) {
        #expect(AppleMorphology.isRegularInflection(form, of: base))
    }

    @Test(arguments: [
        ("recruitted", "recruit"),
        ("suitted", "suit"),
        ("quailled", "quail"),
    ])
    func nonQuVowelClustersDoNotDoubleFinalConsonant(form: String, base: String) {
        #expect(!AppleMorphology.isRegularInflection(form, of: base))
    }
}
