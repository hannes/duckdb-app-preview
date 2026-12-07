// `duckdb` in the person's own shell, found out without running a shell (PathCheck), when
// that happens (PathCheckSequence) and what an answer to the question means (PathQuestion).
// The files exist only here.
import Foundation
import Testing
@testable import LauncherCore

/// Files that exist only in a test: texts, executables, links.
private struct Files: PathCheck.Files {
    var texts: [String: String] = [:]
    var executables: Set<String> = []
    /// A link and what it resolves to.
    var links: [String: String] = [:]

    func text(atPath path: String) -> String? { texts[path] }
    func isExecutableFile(atPath path: String) -> Bool { executables.contains(path) || links[path].map(executables.contains) == true }
    func names(inDirectory path: String) -> [String] {
        (Array(texts.keys) + Array(executables) + Array(links.keys))
            .filter { ($0 as NSString).deletingLastPathComponent == path }.map { ($0 as NSString).lastPathComponent }.sorted()
    }
    func canonical(_ path: String) -> String { links[path] ?? path }
}

private let home = "/Users/someone"
private let app = "/Applications/DuckDB.app"
private let own = app + "/Contents/Helpers/bin"
private let ownFiles: Set<String> = [own + "/duckdb", app + "/Contents/Helpers/duckdb"]

private func around(_ bundle: String = app, shell: String = "/bin/zsh", translocated: Bool = false, zdotdir: String? = nil,
                    xdg: String? = nil, loginPath: [String]? = ["/usr/bin", "/bin"]) -> PathCheck.Surroundings {
    PathCheck.Surroundings(bundlePath: bundle, homeDirectory: home, isTranslocated: translocated, shellPath: shell,
                           zdotdir: zdotdir, xdgConfigHome: xdg, loginPath: loginPath)
}

private func found(_ files: Files) throws -> PathCheck.Found { try found(around(), files) }
private func found(_ surroundings: PathCheck.Surroundings, _ files: Files) throws -> PathCheck.Found {
    guard case .found(let found) = PathCheck.look(surroundings, files: files) else {
        throw CocoaError(.featureUnsupported)
    }
    return found
}

@Suite struct WhatDuckDBInTheShellIs {
    @Test func onlyFromWhereTheAppIsInstalled() {
        let files = Files(executables: ownFiles)
        #expect(PathCheck.look(around("/Volumes/DuckDB 2.0.1/DuckDB.app"), files: files) == .notInstalled)
        #expect(PathCheck.look(around("/Users/someone/Downloads/DuckDB.app"), files: files) == .notInstalled)
        #expect(PathCheck.look(around(translocated: true), files: files) == .notInstalled)
        #expect(PathCheck.look(around("/private/var/folders/x/T/AppTranslocation/ABC/d/DuckDB.app"), files: files) == .notInstalled)
        #expect(PathCheck.look(around(shell: "/bin/tcsh"), files: files) == .unknownShell("/bin/tcsh"))
    }

    @Test func noStartupFileAndNoDuckDBAnywhere_theBlockIsAdded() throws {
        let it = try found(Files(executables: ownFiles))
        #expect(it.shell == .zsh)
        #expect(it.file == home + "/.zshrc")
        #expect(it.directory == own)
        #expect(it.block == .none)
        #expect(it.other == nil)
        #expect(PathCheck.action(for: it) == .add)
    }

    @Test func theBlockForThisApp_nothing() throws {
        let files = Files(texts: [home + "/.zshrc": "export EDITOR=vim\n\n" + ShellPath.block(directory: own, for: .zsh)], executables: ownFiles)
        let it = try found(files)
        #expect(it.block == .here)
        #expect(PathCheck.action(for: it) == .nothing(settled: true))
        // Also when another duckdb is around: the block is what the person agreed to.
        var more = files
        more.executables.insert("/opt/homebrew/bin/duckdb")
        #expect(PathCheck.action(for: try found(more)) == .nothing(settled: true))
    }

    /// The app was moved (from ~/Applications to /Applications), or another copy wrote the block.
    @Test func theBlockForAnotherPlace_rewrittenWithoutAQuestion() throws {
        let old = ShellPath.block(directory: home + "/Applications/DuckDB.app/Contents/Helpers/bin", for: .zsh)
        let files = Files(texts: [home + "/.zshrc": "export EDITOR=vim\n\n" + old + "alias ll='ls -l'\n"],
                          executables: ownFiles.union(["/opt/homebrew/bin/duckdb"]))
        let it = try found(files)
        #expect(it.block == .elsewhere)
        #expect(PathCheck.action(for: it) == .update)
        // What is then written: the block in its place, nothing else touched.
        #expect(ShellPath.applying(block: ShellPath.block(directory: own, for: .zsh), to: files.texts[home + "/.zshrc"]!)
                == "export EDITOR=vim\n\n" + ShellPath.block(directory: own, for: .zsh) + "alias ll='ls -l'\n")
    }

    @Test func aBlockSomeoneEdited_leftAlone() throws {
        let it = try found(Files(texts: [home + "/.zshrc": "# >>> DuckDB.app >>> mine now\nexport PATH=/x:$PATH\n"], executables: ownFiles))
        #expect(it.block == .damaged)
        #expect(PathCheck.action(for: it) == .nothing(settled: true))
    }

    @Test func anotherDuckDBOnTheLoginShellsPath_ask() throws {
        let files = Files(executables: ownFiles.union(["/custom/tools/duckdb", "/opt/homebrew/bin/duckdb"]))
        let it = try found(around(loginPath: ["/usr/bin", "/custom/tools", "/opt/homebrew/bin"]), files)
        #expect(it.other == "/custom/tools/duckdb")                 // the first on the PATH, not the first of the usual places
        #expect(PathCheck.action(for: it) == .ask(other: "/custom/tools/duckdb"))
    }

    @Test func anotherDuckDBInAUsualPlaceThatTheLoginPathDoesNotHave_ask() throws {
        for place in [home + "/.local/bin", home + "/bin", "/opt/homebrew/bin", "/usr/local/bin", home + "/.duckdb/cli/latest"] {
            let it = try found(Files(executables: ownFiles.union([place + "/duckdb"])))
            #expect(PathCheck.action(for: it) == .ask(other: place + "/duckdb"), "\(place)")
        }
        // Without an environment from the login shell at all (it was given up on): the usual places.
        let it = try found(around(loginPath: nil), Files(executables: ownFiles.union(["/usr/local/bin/duckdb"])))
        #expect(PathCheck.action(for: it) == .ask(other: "/usr/local/bin/duckdb"))
        #expect(PathCheck.usualPlaces(homeDirectory: home + "/").count == 5)
    }

    @Test func aDirectoryNamedDuckdbOrAFileThatCannotBeRunIsNotADuckDB() throws {
        let it = try found(Files(texts: ["/usr/local/bin/duckdb": "notes"], executables: ownFiles))
        #expect(PathCheck.action(for: it) == .add)
    }

    /// ~/.local/bin/duckdb -> this app's duckdb (the person linked it): that is this app's.
    @Test func aLinkToThisAppsDuckDBIsThisApps() throws {
        var files = Files(executables: ownFiles, links: [home + "/.local/bin/duckdb": own + "/duckdb"])
        // In a usual place only: not "another duckdb"; nothing else is there, so the block is added.
        #expect(PathCheck.action(for: try found(files)) == .add)
        // First on the login shell's PATH: duckdb already is this app's.
        let it = try found(around(loginPath: [home + "/.local/bin", "/opt/homebrew/bin"]), files)
        #expect(it.isFirstOnLoginPath)
        #expect(PathCheck.action(for: it) == .nothing(settled: true))
        // A link to the client itself, and one to another duckdb.
        files.links[home + "/bin/duckdb"] = app + "/Contents/Helpers/duckdb"
        #expect(PathCheck.action(for: try found(files)) == .add)
        files.executables.insert("/somewhere/duckdb-1.4")
        files.links["/usr/local/bin/duckdb"] = "/somewhere/duckdb-1.4"
        #expect(PathCheck.action(for: try found(files)) == .ask(other: "/usr/local/bin/duckdb"))
    }

    @Test func thisAppsDirectoryOnTheLoginPathBehindAnother_ask() throws {
        let files = Files(executables: ownFiles.union(["/opt/homebrew/bin/duckdb"]))
        let it = try found(around(loginPath: ["/opt/homebrew/bin", own]), files)
        #expect(PathCheck.action(for: it) == .ask(other: "/opt/homebrew/bin/duckdb"))
        #expect(PathCheck.action(for: try found(around(loginPath: [own + "/", "/opt/homebrew/bin"]), files)) == .nothing(settled: true))
    }

    @Test func relativeEntriesOfThePathAreNotLookedAt() throws {
        let it = try found(around(loginPath: ["bin", ".", ""]), Files(executables: ownFiles.union(["bin/duckdb", "./duckdb", "/duckdb"])))
        #expect(it.other == nil)
    }
}

@Suite struct ADuckDBOfTheShellsOwnMaking {
    @Test func aliasesAndFunctionsInText() {
        for text in ["alias duckdb=/opt/duckdb/duckdb", "  alias duckdb='duckdb -readonly'", "alias ll='ls -l' duckdb=\"x\"", "alias -g duckdb=x",
                     "export A=1; alias duckdb=x", "# a comment\r\nalias duckdb=x\r\n"] {
            #expect(PathCheck.definitionOfDuckDB(in: text, shell: .zsh) == .alias, "\(text)")
            #expect(PathCheck.definitionOfDuckDB(in: text, shell: .bash) == .alias, "\(text)")
        }
        for text in ["duckdb() { command duckdb -readonly \"$@\"; }", "duckdb () {\n  x\n}", "function duckdb {\n x\n}", "function duckdb() {", "\tfunction duckdb\n{"] {
            #expect(PathCheck.definitionOfDuckDB(in: text, shell: .zsh) == .function, "\(text)")
            #expect(PathCheck.definitionOfDuckDB(in: text, shell: .bash) == .function, "\(text)")
        }
        #expect(PathCheck.definitionOfDuckDB(in: "alias duckdb 'duckdb -readonly'", shell: .fish) == .alias)
        #expect(PathCheck.definitionOfDuckDB(in: "alias --save duckdb=x", shell: .fish) == .alias)
        #expect(PathCheck.definitionOfDuckDB(in: "function duckdb\n    command duckdb -readonly $argv\nend", shell: .fish) == .function)
        #expect(PathCheck.definitionOfDuckDB(in: "function duckdb --wraps duckdb", shell: .fish) == .function)
    }

    @Test func whatIsNotOne() {
        for text in ["# alias duckdb=x", "alias duck=duckdb", "alias duckdb2=x", "alias d='duckdb'", "export PATH=$HOME/.duckdb/cli/latest:$PATH",
                     "duckdb --version", "function duckdb_helper {", "duckdbx() {", "echo alias duckdb=x", "aliasduckdb=1", ""] {
            for shell in ShellPath.Shell.allCases {
                #expect(PathCheck.definitionOfDuckDB(in: text, shell: shell) == nil, "\(shell): \(text)")
            }
        }
        #expect(PathCheck.definitionOfDuckDB(in: "alias duckdb x", shell: .zsh) == nil)       // that lists aliases in zsh; it defines none
    }

    /// An alias wins over any PATH: adding would change nothing, asking would promise what
    /// does not happen. The app stays out, and has another look at the next launch.
    @Test func withAnAliasTheAppStaysOut() throws {
        var files = Files(texts: [home + "/.zshrc": "export EDITOR=vim\nalias duckdb='/opt/homebrew/bin/duckdb -readonly'\n"],
                          executables: ownFiles.union(["/opt/homebrew/bin/duckdb"]))
        let it = try found(files)
        #expect(it.definition == .init(kind: .alias, file: home + "/.zshrc"))
        #expect(PathCheck.action(for: it) == .nothing(settled: false))
        // With no other duckdb around, too.
        files.executables = ownFiles
        #expect(PathCheck.action(for: try found(files)) == .nothing(settled: false))
        // The block for another place is still the app's to keep right.
        files.texts[home + "/.zshrc"]! += ShellPath.block(directory: "/elsewhere/DuckDB.app/Contents/Helpers/bin", for: .zsh)
        #expect(PathCheck.action(for: try found(files)) == .update)
    }

    @Test func theFilesEachShellReads() throws {
        // zsh: .zshenv, .zprofile, .zshrc, .zlogin, in ZDOTDIR if there is one (and ~/.zshenv all the same).
        for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            let it = try found(Files(texts: [home + "/" + name: "function duckdb { x }\n"], executables: ownFiles))
            #expect(it.definition == .init(kind: .function, file: home + "/" + name))
        }
        let dotfiles = home + "/.config/zsh"
        let inZdotdir = try found(around(zdotdir: dotfiles), Files(texts: [dotfiles + "/.zshrc": "alias duckdb=x\n"], executables: ownFiles))
        #expect(inZdotdir.definition?.file == dotfiles + "/.zshrc")
        #expect(inZdotdir.file == dotfiles + "/.zshrc")
        #expect(try found(around(zdotdir: dotfiles), Files(texts: [home + "/.zshrc": "alias duckdb=x\n"], executables: ownFiles)).definition == nil)
        #expect(try found(around(zdotdir: dotfiles), Files(texts: [home + "/.zshenv": "alias duckdb=x\n"], executables: ownFiles)).definition != nil)
        // bash: its login files and .bashrc; the block goes to the first login file that exists.
        for name in [".bash_profile", ".bash_login", ".profile", ".bashrc"] {
            let it = try found(around(shell: "/bin/bash"), Files(texts: [home + "/" + name: "alias duckdb=x\n"], executables: ownFiles))
            #expect(it.definition == .init(kind: .alias, file: home + "/" + name))
        }
        let bash = try found(around(shell: "/bin/bash"), Files(texts: [home + "/.profile": "export EDITOR=vim\n"], executables: ownFiles))
        #expect(bash.file == home + "/.profile")
        #expect(PathCheck.action(for: bash) == .add)
        #expect(try found(around(shell: "/bin/bash"), Files(executables: ownFiles)).file == home + "/.bash_profile")
        // A zsh file is nothing to bash.
        #expect(try found(around(shell: "/bin/bash"), Files(texts: [home + "/.zshrc": "alias duckdb=x\n"], executables: ownFiles)).definition == nil)
    }

    @Test func fish() throws {
        let fish = "/opt/homebrew/bin/fish"
        let config = home + "/.config/fish"
        let plain = try found(around(shell: fish), Files(executables: ownFiles))
        #expect(plain.file == config + "/conf.d/duckdb.fish")
        #expect(PathCheck.action(for: plain) == .add)
        let block = ShellPath.block(directory: own, for: .fish)
        #expect(try found(around(shell: fish), Files(texts: [config + "/conf.d/duckdb.fish": block], executables: ownFiles)).block == .here)
        let moved = ShellPath.block(directory: home + "/Applications/DuckDB.app/Contents/Helpers/bin", for: .fish)
        #expect(PathCheck.action(for: try found(around(shell: fish), Files(texts: [config + "/conf.d/duckdb.fish": moved], executables: ownFiles))) == .update)
        let aliased = try found(around(shell: fish), Files(texts: [config + "/config.fish": "alias duckdb 'duckdb -readonly'\n"], executables: ownFiles))
        #expect(aliased.definition == .init(kind: .alias, file: config + "/config.fish"))
        // A function in a file of its name, which fish loads by itself.
        let function = try found(around(shell: fish), Files(texts: [config + "/functions/duckdb.fish": "function duckdb\nend\n"], executables: ownFiles))
        #expect(function.definition == .init(kind: .function, file: config + "/functions/duckdb.fish"))
        #expect(PathCheck.action(for: function) == .nothing(settled: false))
        // XDG_CONFIG_HOME
        let elsewhere = try found(around(shell: fish, xdg: home + "/cfg"), Files(texts: [home + "/cfg/fish/config.fish": "alias duckdb=x\n"], executables: ownFiles))
        #expect(elsewhere.file == home + "/cfg/fish/conf.d/duckdb.fish")
        #expect(elsewhere.definition != nil)
    }

    /// Against real files: the real file system behind the same protocol.
    @Test func withRealFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pathcheck-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = Paths.canonical(NSTemporaryDirectory()) + "/" + root.lastPathComponent
        func make(_ path: String, _ text: String, executable: Bool = false) throws {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: URL(fileURLWithPath: path))
            if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
        }
        let app = home + "/Applications/DuckDB.app"
        try make(app + "/Contents/Helpers/bin/duckdb", "wrapper", executable: true)
        try make(app + "/Contents/Helpers/duckdb", "client", executable: true)
        try make(home + "/.zshrc", "export EDITOR=vim\n")
        try make(home + "/tools/duckdb-1.4", "other", executable: true)
        try FileManager.default.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home + "/bin/duckdb", withIntermediateDirectories: true)        // a directory of that name
        let surroundings = PathCheck.Surroundings(bundlePath: app, homeDirectory: home, isTranslocated: false, shellPath: "/bin/zsh",
                                                  zdotdir: nil, xdgConfigHome: nil, loginPath: ["/usr/bin", "/bin"])
        func look() throws -> PathCheck.Found {
            // (The usual places in this home only: /opt/homebrew/bin of the Mac the test runs on may well have a duckdb.)
            guard case .found(let found) = PathCheck.look(surroundings, usualPlaces: [home + "/.local/bin", home + "/bin"]) else { throw CocoaError(.featureUnsupported) }
            return found
        }
        #expect(PathCheck.action(for: try look()) == .add)
        // A link to this app's duckdb, then one to another.
        try FileManager.default.createSymbolicLink(atPath: home + "/.local/bin/duckdb", withDestinationPath: app + "/Contents/Helpers/bin/duckdb")
        #expect(PathCheck.action(for: try look()) == .add)
        try FileManager.default.removeItem(atPath: home + "/.local/bin/duckdb")
        try FileManager.default.createSymbolicLink(atPath: home + "/.local/bin/duckdb", withDestinationPath: "../../tools/duckdb-1.4")
        #expect(PathCheck.action(for: try look()) == .ask(other: home + "/.local/bin/duckdb"))
        // A link that points at nothing is no duckdb.
        try FileManager.default.removeItem(atPath: home + "/tools/duckdb-1.4")
        #expect(PathCheck.action(for: try look()) == .add)
        // The block written, then found.
        #expect(try ShellPath.addBlock(ShellPath.block(directory: try look().directory, for: .zsh), toStartupFile: URL(fileURLWithPath: try look().file)) == .written)
        #expect(try look().block == .here)
        // A startup file that is not text is read as "nothing there"; nothing is written into it either.
        try Data([0xff, 0xfe, 0x00, 0x80]).write(to: URL(fileURLWithPath: home + "/.zshrc"))
        #expect(try look().block == .none)
        #expect(throws: (any Error).self) { try ShellPath.addBlock(ShellPath.block(directory: app, for: .zsh), toStartupFile: URL(fileURLWithPath: home + "/.zshrc")) }
    }
}

@Suite struct WhenThePathIsLookedInto {
    @Test func afterTheWindowHasBeenUpAndTheEnvironmentIsThere_inEitherOrder_once() {
        var first = PathCheckSequence()
        #expect(first.stage == .waiting)
        do { let was = first.theFirstWindowHasBeenUp(openWindows: 1); #expect(!was) }        // the shell has not answered
        do { let was = first.theEnvironmentIsThere(); #expect(was) }
        #expect(first.stage == .looking)
        do { let was = first.theEnvironmentIsThere(); #expect(!was) }
        do { let was = first.theFirstWindowHasBeenUp(openWindows: 1); #expect(!was) }

        var second = PathCheckSequence()
        do { let was = second.theEnvironmentIsThere(); #expect(!was) }                        // the usual order: the shell answers before the window is drawn
        #expect(second.stage == .waiting)
        do { let was = second.theFirstWindowHasBeenUp(openWindows: 2); #expect(was) }
        do { let was = second.theFirstWindowHasBeenUp(openWindows: 2); #expect(!was) }
    }

    @Test func theWindowWasClosedBeforeItsMomentWasUp_nothingInThisLaunch() {
        var sequence = PathCheckSequence()
        do { let was = sequence.theEnvironmentIsThere(); #expect(!was) }
        do { let was = sequence.theFirstWindowHasBeenUp(openWindows: 0); #expect(!was) }
        #expect(sequence.stage == .over)
        do { let was = sequence.theEnvironmentIsThere(); #expect(!was) }
        do { let was = sequence.looked(.add, openWindows: 0, windowIsFree: false); #expect(was == .nothing) }        // a look that was never started
    }

    private func looking() -> PathCheckSequence {
        var sequence = PathCheckSequence()
        _ = sequence.theEnvironmentIsThere()
        _ = sequence.theFirstWindowHasBeenUp(openWindows: 1)
        return sequence
    }

    @Test func whatFollowsTheLook() {
        var sequence = looking()
        do { let was = sequence.looked(.nothing(settled: true), openWindows: 1, windowIsFree: true); #expect(was == .noteSettled) }
        #expect(sequence.stage == .over)
        sequence = looking()
        do { let was = sequence.looked(.nothing(settled: false), openWindows: 1, windowIsFree: true); #expect(was == .nothing) }
        sequence = looking()
        do { let was = sequence.looked(.add, openWindows: 1, windowIsFree: true); #expect(was == .write) }
        do { let was = sequence.looked(.add, openWindows: 1, windowIsFree: true); #expect(was == .nothing) }          // once
        sequence = looking()
        do { let was = sequence.looked(.update, openWindows: 1, windowIsFree: false); #expect(was == .write) }
        sequence = looking()
        do { let was = sequence.looked(.ask(other: "/x/duckdb"), openWindows: 1, windowIsFree: true); #expect(was == .ask(other: "/x/duckdb")) }
        #expect(sequence.stage == .asking)
        do { let was = sequence.looked(.ask(other: "/x/duckdb"), openWindows: 1, windowIsFree: true); #expect(was == .nothing) }
        sequence.answered()
        #expect(sequence.stage == .over)
    }

    /// Quit, or the last window closed, while the files were being read.
    @Test func noWindowLeftWhenTheLookIsOver() {
        var sequence = looking()
        do { let was = sequence.looked(.ask(other: "/x/duckdb"), openWindows: 0, windowIsFree: false); #expect(was == .nothing) }
        #expect(sequence.stage == .over)
        // What needs no question is still done: one small file, written in one step.
        sequence = looking()
        do { let was = sequence.looked(.add, openWindows: 0, windowIsFree: false); #expect(was == .write) }
    }

    /// The window in front has a sheet of its own (the question before closing): the PATH
    /// question waits, and gives up after a minute.
    @Test func theQuestionWaitsForAWindowWithoutASheet() {
        var sequence = looking()
        do { let was = sequence.looked(.ask(other: "/x/duckdb"), openWindows: 1, windowIsFree: false); #expect(was == .askLater) }
        do { let was = sequence.looked(.ask(other: "/x/duckdb"), openWindows: 1, windowIsFree: false); #expect(was == .askLater) }
        do { let was = sequence.looked(.ask(other: "/x/duckdb"), openWindows: 1, windowIsFree: true); #expect(was == .ask(other: "/x/duckdb")) }
        sequence = looking()
        var answers: [PathCheckSequence.Next] = []
        for _ in 0..<PathCheckSequence.timesToLookForAWindow { answers.append(sequence.looked(.ask(other: "/x/duckdb"), openWindows: 1, windowIsFree: false)) }
        #expect(answers.dropLast().allSatisfy { $0 == .askLater })
        #expect(answers.last == .nothing)
        #expect(sequence.stage == .over)
    }
}

@Suite struct TheQuestionAboutThePath {
    @Test func whatAnAnswerLeavesBehind() {
        #expect(PathQuestion.record(after: .add) == .nothing)
        #expect(PathQuestion.record(after: .notNow(doNotAskAgain: false)) == .declined)        // asked again with the next version
        #expect(PathQuestion.record(after: .notNow(doNotAskAgain: true)) == .suppressed)
        // The window was closed under it, the app quit: as if it had not been asked.
        #expect(PathQuestion.record(after: .unanswered) == .nothing)
    }

    /// The person may be typing a statement when it appears.
    @Test func noKeyTypedIntoDuckDBSaysAdd() {
        #expect(PathQuestion.addKey.isEmpty)
        #expect(PathQuestion.notNowKey == "\u{1b}")
        for typed in ["\r", "\n", " ", "\u{3}", "y", ";"] {
            #expect(PathQuestion.addKey != typed)
            #expect(PathQuestion.notNowKey != typed)
        }
        #expect(!PathQuestion.takesAnswers(shownFor: 0))
        #expect(!PathQuestion.takesAnswers(shownFor: 0.5))
        #expect(PathQuestion.takesAnswers(shownFor: PathQuestion.holdOff))
        #expect(PathQuestion.holdOff >= 1)
        #expect(PathQuestion.add == "Add to PATH" && PathQuestion.notNow == "Not Now" && PathQuestion.doNotAskAgain == "Do not ask again")
    }
}
