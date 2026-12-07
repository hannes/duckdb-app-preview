// What the model is asked: the measured wording, the cheat-sheet, the schema, the question,
// a follow-up's previous statement, refused drafts with DuckDB's words, the grammar; what is
// left out when it does not fit; and what is read out of the model's answer.
import Assistant
@testable import AssistantLlama
import Foundation
import Testing

@Suite struct ThePrompt {
    @Test func theSystemMessageIsTheInstructionAndTheCheatSheetAndNeverChanges() throws {
        let first = try #require(LlamaPrompt.chat(for: request("one"), cheatSheet: "CHEAT", contextTokens: 16_384))
        let second = try #require(LlamaPrompt.chat(for: request("two", schema: "other"), cheatSheet: "CHEAT", contextTokens: 16_384))
        #expect(first.messages[0].role == "system" && first.messages[0].content == LlamaPrompt.instruction + "\n\nCHEAT")
        #expect(first.messages[0] == second.messages[0])
        #expect(!first.messages[0].content.contains("the app's brief"))
        // Without the resource the app's brief stands in.
        let without = try #require(LlamaPrompt.chat(for: request(), cheatSheet: nil, contextTokens: 16_384))
        #expect(without.messages[0].content.hasSuffix("the app's brief"))
    }

    @Test func theUserMessageHasTheSchemaThenTheQuestion() throws {
        let chat = try #require(LlamaPrompt.chat(for: request("How many ducks?"), cheatSheet: "CHEAT", contextTokens: 16_384))
        #expect(chat.messages.count == 2)
        #expect(chat.messages[1] == LlamaMessage("user", "main.ducks (table)\n  id BIGINT\n\nQuestion: How many ducks?"))
        #expect(chat.grammar == LlamaPrompt.sqlGrammar && chat.temperature == 0 && chat.maxTokens == 1024)
    }

    @Test func aFollowUpCarriesThePreviousQuestionItsStatementAndColumns() throws {
        let previous = PreviousStatement(question: "Revenue by country", sql: "SELECT country, sum(total) FROM orders GROUP BY ALL", columns: ["country VARCHAR", "sum(total) DOUBLE"])
        let chat = try #require(LlamaPrompt.chat(for: request("only for 2024", previous: previous), cheatSheet: "CHEAT", contextTokens: 16_384))
        let text = chat.messages[1].content
        #expect(text.contains("The question before this one was: Revenue by country"))
        #expect(text.contains("```sql\nSELECT country, sum(total) FROM orders GROUP BY ALL\n```"))
        #expect(text.contains("country VARCHAR, sum(total) DOUBLE"))
        #expect(text.hasSuffix("Question: only for 2024"))
    }

    @Test func everyRefusedDraftIsAnExchangeWithDuckDBsMessage() throws {
        let attempts = [SQLAttempt(sql: "SELECT nope FROM ducks", error: "Binder Error: Referenced column \"nope\" not found"), SQLAttempt(sql: "SELECT 1 +", error: "Parser Error: syntax error at end of input")]
        let chat = try #require(LlamaPrompt.chat(for: request(attempts: attempts), cheatSheet: "CHEAT", contextTokens: 16_384))
        #expect(chat.messages.map(\.role) == ["system", "user", "assistant", "user", "assistant", "user"])
        #expect(chat.messages[2].content == "```sql\nSELECT nope FROM ducks\n```")
        #expect(chat.messages[3].content.hasPrefix("DuckDB rejected that statement:\nBinder Error: Referenced column \"nope\" not found\n\nFix it"))
        #expect(chat.messages[5].content.contains("Parser Error"))
    }

    @Test func aModelThatRepeatsARefusedDraftIsToldSoAndSamples() throws {
        let same = SQLAttempt(sql: "SELECT nope FROM ducks", error: "Binder Error: no such column")
        let once = try #require(LlamaPrompt.chat(for: request(attempts: [same]), cheatSheet: "CHEAT", contextTokens: 16_384))
        #expect(once.temperature == 0 && once.seed == 1 && once.messages[3].content.hasPrefix("DuckDB rejected that statement:"))
        let twice = try #require(LlamaPrompt.chat(for: request(attempts: [same, same]), cheatSheet: "CHEAT", contextTokens: 16_384))
        #expect(twice.temperature > 0 && twice.seed == 2)
        #expect(twice.messages[3].content.hasPrefix("DuckDB rejected that statement:") && twice.messages[5].content.hasPrefix("That is the same statement as before"))
        // Another draft that was refused is not a repetition.
        let other = try #require(LlamaPrompt.chat(for: request(attempts: [same, SQLAttempt(sql: "SELECT 1 +", error: "Parser Error")]), cheatSheet: "CHEAT", contextTokens: 16_384))
        #expect(other.temperature == 0 && other.messages[5].content.hasPrefix("DuckDB rejected that statement:"))
    }

    @Test func wordsAreAllowedOnlyWhenDocumentationWasLookedUp() throws {
        let passage = DocPassage(id: "csv/options", title: "Reading CSV Files", section: "Options", text: "delim sets the delimiter.")
        let chat = try #require(LlamaPrompt.chat(for: request("How do I read a CSV file?", documentation: [passage]), cheatSheet: "CHEAT", contextTokens: 16_384))
        #expect(chat.grammar == LlamaPrompt.sqlOrWordsGrammar)
        #expect(chat.messages[1].content.contains("## Reading CSV Files › Options (ID: csv/options)\ndelim sets the delimiter."))
        #expect(chat.messages[1].content.contains("{{doc:ID}}"))
    }

    @Test func whatDoesNotFitIsLeftOutDocumentationFirstThenOldDraftsAndTheRestIsTooLong() throws {
        let passage = DocPassage(id: "a", title: "A", text: String(repeating: "word ", count: 1_200))
        let attempts = (1...3).map { SQLAttempt(sql: "SELECT \($0) " + String(repeating: "x", count: 1_500), error: "Parser Error \($0)") }
        let tight = try #require(LlamaPrompt.chat(for: request(attempts: attempts, documentation: [passage]), cheatSheet: "CHEAT", contextTokens: 2_048))
        #expect(!tight.messages[1].content.contains("Documentation:") && tight.grammar == LlamaPrompt.sqlGrammar)
        #expect(tight.messages.count < 8 && tight.messages.last?.content.contains("Parser Error 3") == true)
        #expect(LlamaPrompt.chat(for: request(schema: String(repeating: "column_name BIGINT\n", count: 4_000)), cheatSheet: "CHEAT", contextTokens: 4_096) == nil)
    }

    @Test func theStatementIsReadOutOfTheAnswer() {
        #expect(LlamaPrompt.statement(in: "```sql\nSELECT 1;\n```") == "SELECT 1")
        #expect(LlamaPrompt.statement(in: "```sql\nSELECT a,\n  b\nFROM t\n```\n") == "SELECT a,\n  b\nFROM t")
        #expect(LlamaPrompt.statement(in: "```sql\nSELECT 1") == "SELECT 1")
        #expect(LlamaPrompt.statement(in: "FROM ducks LIMIT 3") == "FROM ducks LIMIT 3")
        #expect(LlamaPrompt.statement(in: "You read a CSV file with read_csv.") == nil)
    }

    @Test func theRequestBodyIsWhatTheHelperTakes() throws {
        var chat = LlamaChat(messages: [LlamaMessage("user", "hi")], grammar: "root ::= \"a\"")
        chat.maxTokens = 64
        let body = try #require(try JSONSerialization.jsonObject(with: chat.body) as? [String: Any])
        #expect(body["stream"] as? Bool == true && body["temperature"] as? Double == 0 && body["max_tokens"] as? Int == 64)
        #expect(body["grammar"] as? String == "root ::= \"a\"")
        #expect((body["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool == false)
    }

    @Test func theCheatSheetOfTheCheckoutIsFound() throws {
        let text = try #require(LlamaRuntime.cheatSheet(environment: [:]))
        #expect(text.hasPrefix("# DuckDB 2.0 SQL cheat-sheet") && text.contains("Lambdas are Python-style"))
    }
}
