import Testing
@testable import LibrettoEngine

struct FormulaTests {
    private func value(_ code: String) -> String? {
        var sequences: [String: Int] = [:]
        return Fields.result(of: Fields.words(code), paragraph: Paragraph(), environment: FieldEnvironment(),
                             bookmarks: ["Price": "19.50"], sequences: &sequences)
    }

    @Test func numericExpressions() {
        #expect(value("= 1 + 2 * 3") == "7")
        #expect(value("=(1+2)*3") == "9")
        #expect(value("=ROUND(Price*1.1, 2) \\# \"0.00\"") == "21.45")
        #expect(value("= Price * 2 \\# \"#,##0.00\"") == "39.00")
        #expect(value("=SUM(12, MAX(2, 3), 5)") == "20")
        #expect(value("= 100 * 25%") == "25")
        #expect(value("= 1/0") == nil)
        #expect(value("=MISSING(0)") == nil)
        #expect(value("=1+2 ignored") == nil)
        #expect(value("=" + String(repeating: "(", count: 100) + "1") == nil)
    }

    @Test func conditionalExpressions() {
        #expect(value("IF 10 > 2 \"more than two\" \"less\" \\* Upper") == "MORE THAN TWO")
        #expect(value("IF \"ABC\" = \"abc\" \"Yes\" \"No\"") == "Yes")
        #expect(value("IF 1 >= 2 \"big\" \"small\"") == "small")
        #expect(value("IF 1 ?? 2 \"big\" \"small\"") == nil)
    }
}
