// The built-in help without a screen and without the app: how a topic's file is read, where
// its links lead, and what a search finds. (The files held against the app's real menus,
// settings and constants: Tests/AppTests/HelpTests.swift.)
import Foundation
import Testing
@testable import Workbench

private let menu = HelpMenu(items: [
    .init(path: ["File", "Open…"], keys: "⌘O"),
    .init(path: ["File", "New Database File…"]),
    .init(path: ["Edit", "Find", "Find…"], keys: "⌘F"),
    .init(path: ["Query", "Run"], keys: "⌘↩"),
])
private let values = HelpValues(menu: menu, values: ["size": "5.7 GB"])

@Suite struct TheHelpsFiles {
    @Test func aFileIsReadAsTheBlocksOfAnAnswerWithWhatTheHelpAdds() {
        let file = """
        # A topic

        First **bold**, *italic*, `code` and [a link](help:editor#tabs) to [the web](https://duckdb.org/docs/stable/).

        ## A part {#part}

        - one
        - two with {{menu:File > Open…}}

        ```sql
        ## not a heading
        SELECT 1;
        ```

        ### Smaller

        | Keys | What |
        |---|---|
        | {{key:Query > Run}} | Runs |

        It says {{says:Nothing has been run.}} It is {{size}}; press {{ui:Run This}} or see {{setting:Data > Results:}} and {{menu:File > New Database File…}}.
        """
        let document = HelpDocument.parse(file, values: values)
        #expect(document.problems.isEmpty, "\(document.problems)")
        #expect(document.title == "A topic")
        #expect(document.anchors == ["part": 1])
        #expect(document.pieces.count == 7)
        #expect(document.pieces[0].block == .paragraph([.text("First "), .bold("bold"), .text(", "), .italic("italic"), .text(", "), .code("code"), .text(" and "),
                                                        .link("a link", to: "help:editor#tabs"), .text(" to "), .link("the web", to: "https://duckdb.org/docs/stable/"), .text(".")]))
        #expect(document.pieces[1] == .init(block: .heading(level: 2, [.text("A part")]), anchor: "part"))
        #expect(document.pieces[2].block == .list(ordered: false, items: [[.text("one")], [.text("two with File > Open… (⌘O)")]]))
        #expect(document.pieces[3].block == .code(language: "sql", text: "## not a heading\nSELECT 1;"))
        #expect(document.pieces[4] == .init(block: .heading(level: 3, [.text("Smaller")])))
        guard case .table(let table) = document.pieces[5].block else { Issue.record("no table: \(document.pieces[5])"); return }
        #expect(table.header == [[.text("Keys")], [.text("What")]] && table.rows == [[[.text("⌘↩")], [.text("Runs")]]])
        #expect(document.pieces[6].block == .paragraph([.text("It says “Nothing has been run.” It is 5.7 GB; press "), .bold("Run This"), .text(" or see "), .bold("Results"), .text(" and File > New Database File….")]))
        #expect(document.links == ["help:editor#tabs", "https://duckdb.org/docs/stable/"])
        #expect(Set(document.mentions) == [.menu("File > Open…"), .key("Query > Run"), .value("size"), .ui("Run This"), .ui("Nothing has been run."), .setting(pane: "Data", name: "Results:"), .menu("File > New Database File…")])
        #expect(document.plainText.contains("two with File > Open… (⌘O)") && !document.plainText.contains("{{"))
        #expect(document.sections.map(\.heading) == [nil, "A part", "Smaller"])
        #expect(document.sections.map(\.piece) == [0, 1, 4])
    }

    @Test func whatTheHelpCannotShowOrDoesNotKnowIsAProblem() {
        func problems(_ text: String) -> [String] { HelpDocument.parse("# T\n\n" + text, values: values).problems }
        #expect(problems("fine").isEmpty)
        #expect(HelpDocument.parse("no title").problems == ["no title: the first line must be \"# Title\""])
        #expect(problems("{{menu:File > Print…}}") == ["the menu bar has no File > Print…"])
        #expect(problems("{{key:File > New Database File…}}") == ["File > New Database File… has no key"])
        #expect(problems("{{nothing}}").first == "nothing fills {{nothing}}")
        #expect(problems("{{open").first == "\"{{\" without \"}}\"")
        #expect(problems("{{setting:Results}}").count == 1)
        #expect(problems("{{shortcuts}}").isEmpty)
        #expect(HelpDocument.parse("# T\n\n{{shortcuts}}").problems == ["there is no menu bar to list the keys of"])
        #expect(problems("## A {#a}\n\nx\n\n## B {#a}\n\ny") == ["the anchor a is there twice"])
        #expect(problems("## A {#Not This}\n\nx").count == 1)
        #expect(problems("```\nopen").contains("a code block that is not closed"))
        #expect(problems("> quoted").count == 1 && problems("![a picture](x.png)").count >= 1 && problems("---").count == 1)
        #expect(problems("- a\n  - b").count == 1)
        #expect(problems("a **star left").count == 1 && problems("a `tick left").count == 1)
        #expect(problems("[x](help:nowhere)") == ["help:nowhere is not a place in the help"])
        #expect(problems("[x](http://plain.example)").count == 1 && problems("[x](file:///etc/passwd)").count == 1)
        #expect(problems("## A [link](help:editor)\n\nx") == ["a link in a heading"])
        #expect(problems("| a | b |\n|---|---|\n| [x](help:editor) | y |") == ["a link in a table"])
        // An asterisk that is no emphasis stays one, and is no problem.
        #expect(HelpDocument.linksAndItalics(in: "2 * 3 and * alone, *yes* and count(*)") == [.text("2 * 3 and * alone, "), .italic("yes"), .text(" and count(*)")])
    }

    @Test func thePlacesOfTheHelpAreWrittenOneWay() {
        #expect(HelpLink("help:editor") == HelpLink(.editor) && HelpLink("help:editor#tabs") == HelpLink(.editor, "tabs"))
        #expect(HelpLink(.gettingStarted, "modes").written == "help:getting-started#modes" && HelpLink(HelpLink(.files, "views").written) == HelpLink(.files, "views"))
        for bad in ["help:", "help:nope", "help:editor#", "help:editor#Tabs", "help:editor#a b", "help:Editor", "editor", "https://help/editor", "help://editor",
                    "help:editor#" + String(repeating: "a", count: 41), ""] {
            #expect(HelpLink(bad) == nil, "\(bad) was taken")
        }
        #expect(HelpTopic.allCases.count == 12 && Set(HelpTopic.allCases.map(\.title)).count == 12)
        #expect(Set(SettingsPane.allCases.map { HelpPlace($0) }).count == SettingsPane.allCases.count)
    }

    @Test func theMenuBarIsListedMenuByMenu() {
        #expect(menu.item("File > Open…")?.keys == "⌘O" && menu.item("Edit > Find > Find…")?.keys == "⌘F" && menu.item("Open…") == nil)
        #expect(menu.markdown() == """
        ## The File menu

        | Command | Keys |
        |---|---|
        | Open… | ⌘O |

        ## The Edit menu

        | Command | Keys |
        |---|---|
        | Find > Find… | ⌘F |

        ## The Query menu

        | Command | Keys |
        |---|---|
        | Run | ⌘↩ |
        """)
    }

    @Test func everyFileIsThereWithItsTitleAndItsLinksLeadSomewhere() throws {
        let directory = try #require(HelpContent.directory(resources: nil))
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        // Every file in the folder is a topic (a file nobody lists would never be shown), and every topic has its file.
        #expect(Set(names) == Set(HelpTopic.allCases.map { $0.rawValue + ".md" }))
        let documents = HelpContent.documents(values: HelpValues(), in: directory)
        var links = 0
        for topic in HelpTopic.allCases {
            let document = try #require(documents[topic])
            #expect(document.title == topic.title, "\(topic.rawValue): the file's title is \"\(document.title)\", the list says \"\(topic.title)\"")
            #expect(document.pieces.count >= 6, "\(topic.rawValue) has \(document.pieces.count) pieces")
            #expect(HelpContent.file(topic, in: directory)?.hasSuffix("\n") == true)
            for written in document.links where written.hasPrefix(HelpLink.scheme) {
                links += 1
                guard let link = HelpLink(written) else { Issue.record("\(topic.rawValue): \(written) is not a place in the help"); continue }
                if let anchor = link.anchor { #expect(documents[link.topic]?.anchors[anchor] != nil, "\(topic.rawValue): \(written) has no such anchor") }
            }
            // (What a file names of the app, its menu commands and figures, is held against the app in Tests/AppTests.)
        }
        #expect(links >= 30)
        // Every "?" in the app opens a place that is there.
        for place in HelpPlace.allCases {
            let link = place.link
            #expect(link.anchor.map { documents[link.topic]?.anchors[$0] != nil } ?? true, "the ? button \(place.rawValue) opens \(link.written), which is not there")
        }
        // A copy of the app without its files says so instead of showing nothing.
        let none = HelpContent.documents(values: HelpValues(), in: nil)
        #expect(none[.privacy]?.problems == ["no file for privacy"] && none[.privacy]?.pieces.count == 1)
    }
}

@Suite struct SearchingTheHelp {
    private func documents() -> [HelpTopic: HelpDocument] {
        func page(_ text: String) -> HelpDocument { HelpDocument.parse(text) }
        return [
            .gettingStarted: page("# Getting started\n\nThe app, and the Palmer penguins.\n\n## Opening {#opening}\n\nOpen a file or a folder."),
            .privacy: page("# Privacy and security\n\nNothing leaves this Mac.\n\n## The network {#network}\n\nThe model is a download. A download is checked."),
            .model: page("# The local model\n\nA file on this Mac.\n\n## Getting the model {#download}\n\nPress Download. The download can be paused.\n\n## Memory\n\nIt needs memory."),
        ]
    }

    @Test func whatIsTypedOnAKeyboardFindsWhatThePagesWriteWithTheirOwnMarks() {
        let all: [HelpTopic: HelpDocument] = [.settings: HelpDocument.parse("# Settings\n\nShow a function’s signature. Choose Open… first, then “Keep”.")]
        for query in ["function's", "open...", "\"keep\"", "function’s", "Open…"] {
            #expect(HelpSearch.hits(for: query, in: all).count == 1, "\(query)")
        }
        // The places that are marked are the text's own.
        #expect(HelpSearch.ranges(of: HelpSearch.words("function's"), in: "a function’s b") == [NSRange(location: 2, length: 10)])
        #expect(HelpSearch.ranges(of: HelpSearch.words("open..."), in: "Choose Open… first") == [NSRange(location: 7, length: 5)])
    }

    @Test func aLinkMayHaveParenthesesInItsAddress() {
        #expect(HelpDocument.linksAndItalics(in: "[Bin](https://example.org/wiki/Bin_(statistics)) end") == [.link("Bin", to: "https://example.org/wiki/Bin_(statistics)"), .text(" end")])
        #expect(HelpDocument.linksAndItalics(in: "([here](help:files#kinds)) and [there](help:model)") == [.text("("), .link("here", to: "help:files#kinds"), .text(") and "), .link("there", to: "help:model")])
    }

    @Test func thePartsThatHaveEveryWordAreFoundBestFirst() {
        let all = documents()
        func found(_ query: String) -> [String] { HelpSearch.hits(for: query, in: all).map { $0.topic.rawValue + ($0.heading.map { " › " + $0 } ?? "") } }
        #expect(found("penguins") == ["getting-started"])
        // A topic by its name comes first, then a heading that has the word, then by how often.
        #expect(found("model") == ["model", "model › Getting the model", "privacy › The network"])
        #expect(found("download") == ["model › Getting the model", "privacy › The network"])
        #expect(found("DOWNLOAD  paused") == ["model › Getting the model"])
        #expect(found("privacy") == ["privacy"])
        // Words that are in a topic but in no one part of it: the topic as a whole.
        #expect(found("file memory") == ["model"])
        #expect(found("zebra").isEmpty && found("   ").isEmpty && found("mac zebra").isEmpty)
        let hit = HelpSearch.hits(for: "paused", in: all)[0]
        #expect(hit.piece == 1 && hit.snippet == "Press Download. The download can be paused.")
        #expect(HelpSearch.words(" Égal  to ") == ["egal", "to"])
        #expect(HelpSearch.ranges(of: ["down", "load"], in: "Download the download") == [NSRange(location: 0, length: 4), NSRange(location: 4, length: 4), NSRange(location: 13, length: 4), NSRange(location: 17, length: 4)])
    }

    @Test func aLongLineIsCutAroundTheWord() {
        let line = String(repeating: "before ", count: 30) + "needle " + String(repeating: "after ", count: 30)
        let snippet = HelpSearch.snippet(of: "first line\n" + line, around: ["needle"])
        #expect(snippet.hasPrefix("…") && snippet.hasSuffix("…") && snippet.contains("needle") && snippet.count <= 112)
        #expect(HelpSearch.snippet(of: "short needle", around: ["needle"]) == "short needle")
    }
}
