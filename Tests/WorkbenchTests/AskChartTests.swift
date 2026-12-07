// The "Chart" switch of a result in Ask: what it shows is kept with the conversation and
// comes back; a conversation saved before there were charts loads as it was; a result's rows
// become a chart's table by the columns' types.
import DuckDBEngine
import DuckDBEngineMock
import Foundation
import Testing
import VegaLite
@testable import Workbench

@Test func aConversationSavedBeforeChartsLoadsUnchangedAndAChartIsKept() throws {
    // A block as it was written before the field existed.
    let old = #"{"id":"r1","sql":"SELECT 1","style":"table","rowCount":3,"columnNames":["a"],"isComplete":true,"keptID":"k1"}"#
    var block = try JSONDecoder().decode(AskDataBlock.self, from: Data(old.utf8))
    #expect(block.chart == nil && block.keptID == "k1" && block.rowCount == 3)
    // Without a chart nothing new is written.
    let plain = String(decoding: try JSONEncoder().encode(block), as: UTF8.self)
    #expect(!plain.contains("chart"))
    block.chart = AskChart(spec: #"{"mark":"bar"}"#, isShown: true)
    let back = try JSONDecoder().decode(AskDataBlock.self, from: try JSONEncoder().encode(block))
    #expect(back == block && back.chart?.isShown == true)
    // A spec that is no longer one (or never was) does not keep the block from loading: it is text.
    let odd = #"{"id":"r1","sql":"SELECT 1","style":"table","rowCount":3,"columnNames":["a"],"isComplete":true,"chart":{"spec":"not json","isShown":true}}"#
    let oddBlock = try JSONDecoder().decode(AskDataBlock.self, from: Data(odd.utf8))
    #expect(oddBlock.chart?.spec == "not json")
    // In a whole conversation.
    var turn = AskTurn(question: "q")
    turn.blocks = [.prose("p"), .data(block)]
    let state = PersistedConversation(turns: [turn])
    let restored = try JSONDecoder().decode(PersistedConversation.self, from: try JSONEncoder().encode(state))
    #expect(restored.turns.first?.dataBlocks.first?.chart == block.chart)
}

@Test func aResultsColumnsAndCellsBecomeAChartsTable() throws {
    let columns = AskCharts.columns(of: [
        ResultColumn(name: "n", typeName: "DECIMAL(12,2)", typeClass: .number), ResultColumn(name: "d", typeName: "DATE", typeClass: .temporal),
        ResultColumn(name: "ts", typeName: "TIMESTAMP WITH TIME ZONE", typeClass: .temporal), ResultColumn(name: "t", typeName: "TIME", typeClass: .temporal),
        ResultColumn(name: "s", typeName: "VARCHAR", typeClass: .text), ResultColumn(name: "b", typeName: "BOOLEAN", typeClass: .boolean),
        ResultColumn(name: "l", typeName: "INTEGER[]", typeClass: .nested), ResultColumn(name: "e", typeName: "ENUM('a', 'b')", typeClass: .other),
    ])
    #expect(columns.map(\.kind) == [.number, .date, .date, .text, .text, .boolean, .other, .text])
    let zone = TimeZone(identifier: "America/Los_Angeles")!
    let table = DataTable(columns: columns, cells: [["2288700.00", "2024-03-10", "2024-03-10 12:00:00+01", "12:00:00", "x", "true", "[1]", "a"], [nil, nil, nil, nil, nil, nil, nil, nil]], timeZone: zone)
    let date = JSDate(timeZone: zone)
    #expect(table.rows[0]["n"] == .number(2288700))
    #expect(table.rows[0]["d"] == .date(date.make(2024, 2, 10)))
    #expect(table.rows[0]["ts"] == .date(JSDate.utc(2024, 2, 10, 11)))
    #expect(table.rows[0]["b"] == .bool(true) && table.rows[0]["s"] == .string("x"))
    let allNull = table.rows[1].values.allSatisfy { $0.isNull }
    #expect(allNull)
    #expect(AskCharts.Failure.tooManyRows(9000).localizedDescription.contains("rows are too many to draw as they are"))
}
