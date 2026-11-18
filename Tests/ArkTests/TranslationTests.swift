import Foundation
import Testing
@testable import Ark

extension AllTests {
    /// Translate Page: what goes to macOS's translation and what comes back.
    @Suite(.serialized) struct TranslationTests {
        @Test func aPieceStartsAndEndsAsTheOriginalDid() {
            // A link's words in mid-sentence stay in lower case.
            #expect(PageTranslation.fit("A link", to: "un lien") == "a link")
            // A heading doesn't gain a full stop; a sentence keeps its own.
            #expect(PageTranslation.fit("Hello, everyone.", to: "Bonjour le monde") == "Hello, everyone")
            #expect(PageTranslation.fit("It rains.", to: "Il pleut.") == "It rains.")
            #expect(PageTranslation.fit("Really?", to: "Vraiment ?") == "Really?")
            // A name the translator capitalizes because the original did stays so.
            #expect(PageTranslation.fit("Paris", to: "Paris") == "Paris")
        }

        @Test func languagesCompareByLanguageNotRegion() {
            let english = Locale.Language(identifier: "en-US")
            #expect(PageTranslation.sameLanguage(english, Locale.Language(identifier: "en-EG")))
            #expect(!PageTranslation.sameLanguage(english, Locale.Language(identifier: "fr")))
            // Chinese written two ways is two languages to read.
            #expect(!PageTranslation.sameLanguage(Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "zh-Hant")))
        }
    }
}
