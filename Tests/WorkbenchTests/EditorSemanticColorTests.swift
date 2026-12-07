// A keyword that stands where a column stands is a name, and is coloured as one.
import Foundation
import Testing
import DuckDBEngine
@testable import Workbench

@Suite struct EditorSemanticColoring {
    private func names(_ sql: String) -> [String] {
        SemanticColoring.doubtfulKeywords(in: sql, tokens: editorSyntax.tokens(in: sql), syntax: editorSyntax)
            .filter(\.isName).map { (sql as NSString).substring(with: NSRange($0.range)) }
    }

    @Test func keywordsInTheplaceOfNamesAreNames() {
        #expect(names("select a from t where year = 2024 and status = 'paid'") == ["year"])
        #expect(names("select key, first from t order by key") == ["key", "first", "key"])
        // Grammar stays grammar, also the words that can be both.
        #expect(names("select a from t where b is not null order by a desc limit 1").isEmpty)
        #expect(names("select count(*) filter (where a) from t").isEmpty)
        // Half typed: nothing is claimed about what DuckDB cannot place.
        #expect(names("select a from t where yea").isEmpty)
        #expect(names("").isEmpty)
    }
}
