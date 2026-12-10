import Foundation
import Testing
@testable import LauncherCore

private func facts(_ path: String, translocated: Bool = false, readOnly: Bool = false) -> InstallLocation.Facts {
    InstallLocation.Facts(bundlePath: path, homeDirectory: "/Users/someone", isTranslocated: translocated, volumeIsReadOnly: readOnly)
}

/// A temporary directory that is removed when the test is over.
private final class Scratch {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("launchercore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }

    /// A stand-in for an app bundle with one file whose content tells copies apart.
    func makeApp(in folder: String, content: String, quarantined: Bool = false) throws -> URL {
        let app = url.appendingPathComponent(folder).appendingPathComponent("DuckDB.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Helpers"), withIntermediateDirectories: true)
        let file = app.appendingPathComponent("Contents/Helpers/duckdb")
        try Data(content.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        if quarantined {
            for path in [app.path, app.appendingPathComponent("Contents").path, file.path] {
                let value = "0083;6b000000;Safari;11111111-2222-3333-4444-555555555555"
                #expect(setxattr(path, "com.apple.quarantine", value, value.utf8.count, 0, 0) == 0)
            }
        }
        return app
    }
    func folder(_ name: String) throws -> URL {
        let dir = url.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

private func content(of app: URL) -> String? {
    try? String(contentsOf: app.appendingPathComponent("Contents/Helpers/duckdb"), encoding: .utf8)
}
private func hasQuarantine(_ path: String) -> Bool {
    getxattr(path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
}

@Suite struct WhenToOfferTheMove {
    @Test func notFromTheApplicationsFolders() {
        #expect(!InstallLocation.shouldOfferMove(facts("/Applications/DuckDB.app")))
        #expect(!InstallLocation.shouldOfferMove(facts("/Applications/Utilities/DuckDB.app")))
        #expect(!InstallLocation.shouldOfferMove(facts("/Users/someone/Applications/DuckDB.app")))
    }

    @Test func fromTheMountedDiskImage() {
        #expect(InstallLocation.shouldOfferMove(facts("/Volumes/DuckDB 2.0.0/DuckDB.app", readOnly: true)))
    }

    @Test func whenTranslocated() {
        let path = "/private/var/folders/3s/abc/T/AppTranslocation/5079C8CA-2978-4C6C-848D-2F03E0C1448E/d/DuckDB.app"
        #expect(InstallLocation.shouldOfferMove(facts(path, translocated: true, readOnly: true)))
        // The path alone is enough, should the system call not be available.
        #expect(InstallLocation.shouldOfferMove(facts(path)))
        #expect(InstallLocation.looksTranslocated(path))
    }

    @Test func notForACopySomeonePutElsewhereOnPurpose() {
        #expect(!InstallLocation.shouldOfferMove(facts("/Users/someone/Downloads/DuckDB.app")))
        #expect(!InstallLocation.shouldOfferMove(facts("/Users/someone/src/DuckDBApp/build/DuckDB.app")))
        #expect(!InstallLocation.shouldOfferMove(facts("/Volumes/External SSD/Tools/DuckDB.app")))   // writable volume
        #expect(!InstallLocation.shouldOfferMove(facts("/Applications-old/DuckDB.app")) == true)     // not /Applications, but writable: no offer
    }

    @Test func insideIsAboutWholePathComponents() {
        #expect(InstallLocation.isInside("/Applications/DuckDB.app", directory: "/Applications"))
        #expect(InstallLocation.isInside("/Applications", directory: "/Applications/"))
        #expect(!InstallLocation.isInside("/Applications2/DuckDB.app", directory: "/Applications"))
        #expect(InstallLocation.isInside("/Applications/../Applications/DuckDB.app", directory: "/Applications"))
    }

    @Test func aBundleAtTheTopOfItsVolume() {
        #expect(InstallLocation.bundle("/Volumes/DuckDB 2.0.0/DuckDB.app", isAtTopOfVolume: "/Volumes/DuckDB 2.0.0"))
        #expect(InstallLocation.bundle("/Volumes/DuckDB 2.0.0/DuckDB.app", isAtTopOfVolume: "/Volumes/DuckDB 2.0.0/"))
        #expect(!InstallLocation.bundle("/Volumes/Disk/Folder/DuckDB.app", isAtTopOfVolume: "/Volumes/Disk"))
        #expect(!InstallLocation.bundle("/Applications/DuckDB.app", isAtTopOfVolume: "/"))
        #expect(!InstallLocation.bundle("/Volumes/Disk/notes.txt", isAtTopOfVolume: "/Volumes/Disk"))
    }

    @Test func aReadOnlyVolumeWhereverItIsMounted() {
        #expect(InstallLocation.shouldOfferMove(facts("/Users/someone/mnt/DuckDB.app", readOnly: true)))
    }
}

@Suite struct WhereTheAppGoes {
    @Test func theFirstWritableFolder() throws {
        let scratch = try Scratch()
        let system = try scratch.folder("Applications")
        let user = scratch.url.appendingPathComponent("home/Applications")
        #expect(InstallLocation.destinationDirectory(candidates: [system, user]) == system)
    }

    @Test func theUsersFolderWhenTheSystemOneIsNotWritable() throws {
        let scratch = try Scratch()
        let system = try scratch.folder("Applications")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: system.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: system.path) }
        let user = scratch.url.appendingPathComponent("home/Applications")       // does not exist yet
        #expect(InstallLocation.destinationDirectory(candidates: [system, user]) == user)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: user.path, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    @Test func nowhere() throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent("a-file")
        try Data().write(to: file)
        #expect(InstallLocation.destinationDirectory(candidates: [file]) == nil)
        #expect(InstallLocation.destinationDirectory(candidates: []) == nil)
    }
}

@Suite struct TheMove {
    @Test func copiesIntoAnEmptyFolderAndLeavesTheSource() throws {
        let scratch = try Scratch()
        let source = try scratch.makeApp(in: "image", content: "new")
        let apps = try scratch.folder("Applications")
        let installed = try InstallLocation.install(source: source, into: apps)
        #expect(installed.path == apps.appendingPathComponent("DuckDB.app").path)
        #expect(content(of: installed) == "new")
        #expect(content(of: source) == "new")
        #expect(FileManager.default.isExecutableFile(atPath: installed.appendingPathComponent("Contents/Helpers/duckdb").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: apps.path) == ["DuckDB.app"])    // no staging leftovers
    }

    @Test func replacesTheCopyThatIsThere() throws {
        let scratch = try Scratch()
        let source = try scratch.makeApp(in: "image", content: "new")
        let old = try scratch.makeApp(in: "Applications", content: "old")
        try Data("stale".utf8).write(to: old.appendingPathComponent("Contents/only-in-the-old-one"))
        let installed = try InstallLocation.install(source: source, into: old.deletingLastPathComponent())
        #expect(content(of: installed) == "new")
        #expect(!FileManager.default.fileExists(atPath: installed.appendingPathComponent("Contents/only-in-the-old-one").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: old.deletingLastPathComponent().path) == ["DuckDB.app"])
    }

    @Test func aProgramRunningFromTheReplacedCopyKeepsItsFile() throws {
        let scratch = try Scratch()
        let source = try scratch.makeApp(in: "image", content: "new")
        let old = try scratch.makeApp(in: "Applications", content: "old")
        let open = try FileHandle(forReadingFrom: old.appendingPathComponent("Contents/Helpers/duckdb"))
        defer { try? open.close() }
        try InstallLocation.install(source: source, into: old.deletingLastPathComponent())
        #expect(String(data: open.readDataToEndOfFile(), encoding: .utf8) == "old")
    }

    @Test func removesTheQuarantineFromTheCopyOnly() throws {
        let scratch = try Scratch()
        let source = try scratch.makeApp(in: "image", content: "new", quarantined: true)
        let apps = try scratch.folder("Applications")
        let installed = try InstallLocation.install(source: source, into: apps)
        for path in [installed.path, installed.appendingPathComponent("Contents").path,
                     installed.appendingPathComponent("Contents/Helpers/duckdb").path] {
            #expect(!hasQuarantine(path), "\(path)")
        }
        #expect(hasQuarantine(source.path))
        #expect(hasQuarantine(source.appendingPathComponent("Contents/Helpers/duckdb").path))
    }

    @Test func aFailedCopyLeavesWhatWasThere() throws {
        let scratch = try Scratch()
        let old = try scratch.makeApp(in: "Applications", content: "old")
        let apps = old.deletingLastPathComponent()
        let missing = scratch.url.appendingPathComponent("image/DuckDB.app")
        #expect(throws: InstallLocation.MoveError.sourceIsNotAnApp(missing.path)) {
            try InstallLocation.install(source: missing, into: apps)
        }
        let notAnApp = try scratch.folder("image/Folder")
        #expect(throws: InstallLocation.MoveError.self) { try InstallLocation.install(source: notAnApp, into: apps) }
        #expect(content(of: old) == "old")
        #expect(try FileManager.default.contentsOfDirectory(atPath: apps.path) == ["DuckDB.app"])
    }

    /// The copy breaks off in the middle (here: a file that cannot be read). The app that was
    /// there is as it was, and no half-copied folder stays behind.
    @Test func aCopyThatBreaksOffHalfwayLeavesWhatWasThereAndNothingElse() throws {
        let scratch = try Scratch()
        let old = try scratch.makeApp(in: "Applications", content: "old")
        let new = try scratch.makeApp(in: "image", content: "new")
        let unreadable = new.appendingPathComponent("Contents/Resources.bin")
        try Data("secret".utf8).write(to: unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadable.path) }
        #expect(throws: (any Error).self) { try InstallLocation.install(source: new, into: old.deletingLastPathComponent()) }
        #expect(content(of: old) == "old")
        #expect(try FileManager.default.contentsOfDirectory(atPath: old.deletingLastPathComponent().path) == ["DuckDB.app"])
    }

    /// Links inside the bundle (a framework's Versions/Current) stay links, also one that
    /// points out of the bundle: nothing from outside is copied in.
    @Test func linksInTheBundleStayLinks() throws {
        let scratch = try Scratch()
        let new = try scratch.makeApp(in: "image", content: "new")
        let outside = try scratch.folder("outside")
        try Data("not part of the app".utf8).write(to: outside.appendingPathComponent("file"))
        try FileManager.default.createSymbolicLink(atPath: new.appendingPathComponent("Contents/Current").path, withDestinationPath: "Helpers")
        try FileManager.default.createSymbolicLink(atPath: new.appendingPathComponent("Contents/Outside").path, withDestinationPath: outside.path)
        let installed = try InstallLocation.install(source: new, into: try scratch.folder("Applications"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: installed.appendingPathComponent("Contents/Current").path) == "Helpers")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: installed.appendingPathComponent("Contents/Outside").path) == outside.path)
    }

    /// A move that was cut short (the app was force quit, the Mac lost power) left its
    /// half-copied folder, hidden, in the Applications folder. The next move takes it away;
    /// one that is being written right now (another copy of the app, moving itself) stays.
    @Test func whatAnInterruptedMoveLeftBehindIsRemovedByTheNext() throws {
        let scratch = try Scratch()
        let apps = try scratch.folder("Applications")
        let stale = apps.appendingPathComponent(".DuckDB.app.installing-11111111-2222-3333-4444-555555555555")
        let fresh = apps.appendingPathComponent(".DuckDB.app.installing-66666666-7777-8888-9999-000000000000")
        let unrelated = apps.appendingPathComponent(".Other.app.installing-11111111-2222-3333-4444-555555555555")
        for folder in [stale, fresh, unrelated] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        }
        let longAgo = Date().addingTimeInterval(-3 * 3600)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: stale.path)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: unrelated.path)
        let new = try scratch.makeApp(in: "image", content: "new")
        try InstallLocation.install(source: new, into: apps)
        #expect(try FileManager.default.contentsOfDirectory(atPath: apps.path).sorted() == [fresh.lastPathComponent, unrelated.lastPathComponent, "DuckDB.app"].sorted())
    }

    @Test func refusesToInstallOverItself() throws {
        let scratch = try Scratch()
        let app = try scratch.makeApp(in: "Applications", content: "here")
        #expect(throws: InstallLocation.MoveError.sourceIsDestination(app.path)) {
            try InstallLocation.install(source: app, into: app.deletingLastPathComponent())
        }
        #expect(content(of: app) == "here")
    }
}

// MARK: - the shell PATH

private let helpers = "/Applications/DuckDB.app/Contents/Helpers/bin"

private func situation(_ bundle: String = "/Applications/DuckDB.app", translocated: Bool = false, version: String = "2.0.0",
                       suppressed: Bool = false, declined: String? = nil, known: String? = nil) -> ShellPath.Situation {
    ShellPath.Situation(bundlePath: bundle, homeDirectory: "/Users/someone", isTranslocated: translocated, appVersion: version,
                        suppressed: suppressed, declinedVersion: declined, knownOnPathDirectory: known)
}

@Suite struct WhatTheShellSays {
    @Test func whichShell() {
        #expect(ShellPath.Shell(shellPath: "/bin/zsh") == .zsh)
        #expect(ShellPath.Shell(shellPath: "/opt/homebrew/bin/bash") == .bash)
        #expect(ShellPath.Shell(shellPath: "/usr/local/bin/fish") == .fish)
        #expect(ShellPath.Shell(shellPath: "/bin/sh") == nil)
        #expect(ShellPath.Shell(shellPath: "/bin/tcsh") == nil)
        #expect(ShellPath.Shell(shellPath: "") == nil)
    }

    @Test func entries() {
        #expect(ShellPath.pathEntries("/a:/b::/c:") == ["/a", "/b", "/c"])
        #expect(ShellPath.pathEntries("") == [])
    }
}

@Suite struct AQuoteWithAMarkOnIt {
    /// A quote that carries a combining mark is one character with the mark; to a shell it is the quote, and it
    /// is escaped like any other in the line that is written for the shell.
    @Test func isEscapedInAWordForTheShell() {
        #expect(ShellPath.singleQuoted("/Users/someone/it'\u{301}s", for: .zsh) == "'/Users/someone/it'\\''\u{301}s'")
        #expect(ShellPath.singleQuoted("/Users/someone/it'\u{301}s", for: .fish) == "'/Users/someone/it\\'\u{301}s'")
        #expect(ShellPath.singleQuoted("/Users/someone/it's", for: .bash) == "'/Users/someone/it'\\''s'")
    }
}

@Suite struct WhenToAskAboutThePath {
    @Test func onlyFromWhereTheAppIsInstalled() {
        #expect(ShellPath.shouldLook(situation("/Applications/DuckDB.app")))
        #expect(ShellPath.shouldLook(situation("/Users/someone/Applications/DuckDB.app")))
        #expect(!ShellPath.shouldLook(situation("/Volumes/DuckDB 2.0.0/DuckDB.app")))
        #expect(!ShellPath.shouldLook(situation("/Users/someone/Downloads/DuckDB.app")))
        #expect(!ShellPath.shouldLook(situation("/private/var/folders/x/T/AppTranslocation/ABC/d/DuckDB.app")))
        #expect(!ShellPath.shouldLook(situation("/Applications/DuckDB.app", translocated: true)))
    }

    @Test func neverAgainAfterDoNotAskAgain() {
        #expect(!ShellPath.shouldLook(situation(suppressed: true)))
        #expect(!ShellPath.shouldLook(situation(version: "3.0.0", suppressed: true)))
    }

    @Test func afterNotNowOnlyOnceTheVersionHasChanged() {
        #expect(!ShellPath.shouldLook(situation(version: "2.0.0", declined: "2.0.0")))
        #expect(ShellPath.shouldLook(situation(version: "2.0.1", declined: "2.0.0")))
    }

    @Test func notOnceItIsKnownToBeThere() {
        #expect(!ShellPath.shouldLook(situation(known: helpers)))
        #expect(!ShellPath.shouldLook(situation(known: helpers + "/")))
        // The app has moved to the other Applications folder: the old entry no longer counts.
        #expect(ShellPath.shouldLook(situation("/Users/someone/Applications/DuckDB.app", known: helpers)))
    }

    @Test func theDirectoryThatGoesOnThePath() {
        #expect(ShellPath.pathDirectory(bundlePath: "/Applications/DuckDB.app") == helpers)
        #expect(ShellPath.pathDirectory(bundlePath: "/Applications/DuckDB.app/") == helpers)
    }
}

@Suite struct TheStartupFile {
    @Test func zshUsesZshrcAndRespectsZdotdir() throws {
        let home = "/Users/someone"
        #expect(ShellPath.startupFile(for: .zsh, homeDirectory: home, zdotdir: nil, xdgConfigHome: nil).path == "/Users/someone/.zshrc")
        #expect(ShellPath.startupFile(for: .zsh, homeDirectory: home, zdotdir: "/Users/someone/.config/zsh", xdgConfigHome: nil).path
                == "/Users/someone/.config/zsh/.zshrc")
        #expect(ShellPath.startupFile(for: .zsh, homeDirectory: home, zdotdir: "relative", xdgConfigHome: nil).path == "/Users/someone/.zshrc")
    }

    @Test func bashUsesTheFileALoginShellReads() throws {
        let scratch = try Scratch()
        let home = scratch.url.path
        func file() -> String { ShellPath.startupFile(for: .bash, homeDirectory: home, zdotdir: nil, xdgConfigHome: nil).lastPathComponent }
        #expect(file() == ".bash_profile")                                        // none exists: this one is made
        try Data().write(to: scratch.url.appendingPathComponent(".profile"))
        #expect(file() == ".profile")                                             // not shadowed by a new .bash_profile
        try Data().write(to: scratch.url.appendingPathComponent(".bash_login"))
        #expect(file() == ".bash_login")
        try Data().write(to: scratch.url.appendingPathComponent(".bash_profile"))
        #expect(file() == ".bash_profile")
    }

    @Test func fishGetsAFileOfItsOwn() {
        #expect(ShellPath.startupFile(for: .fish, homeDirectory: "/Users/someone", zdotdir: nil, xdgConfigHome: nil).path
                == "/Users/someone/.config/fish/conf.d/duckdb.fish")
        #expect(ShellPath.startupFile(for: .fish, homeDirectory: "/Users/someone", zdotdir: nil, xdgConfigHome: "/Users/someone/cfg").path
                == "/Users/someone/cfg/fish/conf.d/duckdb.fish")
    }

    @Test func theLinePutsTheDirectoryInFront() {
        #expect(ShellPath.pathLine(directory: helpers, for: .zsh) == "export PATH='/Applications/DuckDB.app/Contents/Helpers/bin':\"$PATH\"")
        #expect(ShellPath.pathLine(directory: helpers, for: .bash) == ShellPath.pathLine(directory: helpers, for: .zsh))
        #expect(ShellPath.pathLine(directory: helpers, for: .fish) == "fish_add_path --global --prepend '/Applications/DuckDB.app/Contents/Helpers/bin'")
        #expect(ShellPath.pathLine(directory: "/Users/o'brien/Applications/DuckDB.app/Contents/Helpers/bin", for: .zsh)
                == "export PATH='/Users/o'\\''brien/Applications/DuckDB.app/Contents/Helpers/bin':\"$PATH\"")
    }

    @Test func theBlockIsThreeMarkedLines() {
        let lines = ShellPath.block(directory: helpers, for: .zsh).split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 4 && lines[3].isEmpty)
        #expect(lines[0].hasPrefix("# >>> DuckDB.app >>>") && lines[0].contains("delete these three lines"))
        #expect(lines[1] == ShellPath.pathLine(directory: helpers, for: .zsh)[...])
        #expect(lines[2] == "# <<< DuckDB.app <<<")
    }

    @Test func theLineReallyWorksInTheShells() throws {
        // Run the line in the real zsh and bash (no startup files: an empty home) and ask what duckdb is.
        let scratch = try Scratch()
        let dir = try scratch.folder("it's here/DuckDB.app/Contents/Helpers/bin")
        try Data("#!/bin/sh\n".utf8).write(to: dir.appendingPathComponent("duckdb"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.appendingPathComponent("duckdb").path)
        let other = try scratch.folder("other")
        try FileManager.default.copyItem(at: dir.appendingPathComponent("duckdb"), to: other.appendingPathComponent("duckdb"))
        for (shell, path) in [(ShellPath.Shell.zsh, "/bin/zsh"), (.bash, "/bin/bash")] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["-c", ShellPath.block(directory: dir.path, for: shell) + "command -v duckdb"]
            process.environment = ["HOME": scratch.url.path, "PATH": other.path + ":/usr/bin:/bin"]
            let out = Pipe()
            process.standardOutput = out
            try process.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(String(decoding: data, as: UTF8.self) == dir.path + "/duckdb\n", "\(shell)")
        }
    }
}

@Suite struct WritingTheBlock {
    private let block = ShellPath.block(directory: helpers, for: .zsh)

    @Test func appendedAfterWhatIsThere() {
        #expect(ShellPath.applying(block: block, to: "") == block)
        #expect(ShellPath.applying(block: block, to: "export EDITOR=vim\n") == "export EDITOR=vim\n\n" + block)
        #expect(ShellPath.applying(block: block, to: "export EDITOR=vim") == "export EDITOR=vim\n\n" + block)      // no final line break
        #expect(ShellPath.applying(block: block, to: "export EDITOR=vim\n\n") == "export EDITOR=vim\n\n" + block)
    }

    @Test func twiceIsOnce() {
        let once = ShellPath.applying(block: block, to: "export EDITOR=vim\n")!
        #expect(ShellPath.applying(block: block, to: once) == nil)
        #expect(ShellPath.applying(block: block, to: once + "alias ll='ls -l'\n") == nil)       // also when lines were added after it
    }

    @Test func aBlockForAnotherPlaceIsReplacedWhereItIs() {
        let old = ShellPath.block(directory: "/Users/someone/Applications/DuckDB.app/Contents/Helpers/bin", for: .zsh)
        let content = "export EDITOR=vim\n\n" + old + "alias ll='ls -l'\n"
        #expect(ShellPath.applying(block: block, to: content) == "export EDITOR=vim\n\n" + block + "alias ll='ls -l'\n")
    }

    @Test func aDamagedBlockIsLeftAlone() {
        #expect(ShellPath.applying(block: block, to: "# >>> DuckDB.app >>> something\nexport PATH=x\n") == nil)
    }

    @Test func aBlockThatWasChangedByHandIsLeftAloneWithEverythingInIt() {
        let old = ShellPath.block(directory: "/Users/someone/Applications/DuckDB.app/Contents/Helpers/bin", for: .zsh)
        let lines = old.split(separator: "\n").map(String.init)
        let changed = [
            // A line of the person's own between the markers.
            [lines[0], lines[1], "alias dd=duckdb", lines[2]],
            // The line rewritten, to put the directory last.
            [lines[0], "export PATH=\"$PATH\":'/Users/someone/Applications/DuckDB.app/Contents/Helpers/bin'", lines[2]],
            // The closing line gone, and its words in a later comment: nothing between the two is the app's.
            [lines[0], lines[1], "export EDITOR=vim", "alias ll='ls -l'", "# (the block used to end with \(ShellPath.blockEnd))"],
            // Something after the closing marker on its line.
            [lines[0], lines[1], lines[2] + " keep"],
            // No line between the markers.
            [lines[0], lines[2]],
        ]
        for content in changed.map({ "export EDITOR=vim\n\n" + $0.joined(separator: "\n") + "\nalias la='ls -a'\n" }) {
            #expect(ShellPath.applying(block: block, to: content) == nil, "\(content)")
            #expect(ShellPath.blockState(in: content, block: block) == .damaged, "\(content)")
        }
        // The app's own three lines for another place, with the line ends of another system, are still the block.
        let foreign = "export EDITOR=vim\r\n" + old.replacingOccurrences(of: "\n", with: "\r\n") + "alias la='ls -a'\r\n"
        #expect(ShellPath.blockState(in: foreign, block: block) == .elsewhere)
        #expect(ShellPath.applying(block: block, to: foreign) == "export EDITOR=vim\r\n" + block + "alias la='ls -a'\r\n")
        let fish = ShellPath.block(directory: "/elsewhere/bin", for: .fish)
        #expect(ShellPath.blockState(in: fish, block: ShellPath.block(directory: helpers, for: .fish)) == .elsewhere)
    }

    @Test func aFileThatMayNotBeWrittenIsNotReplaced() throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent(".zshrc")
        try Data("export EDITOR=vim\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        #expect(throws: (any Error).self) { try ShellPath.addBlock(block, toStartupFile: file) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "export EDITOR=vim\n")
        #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o444)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.url.path) == [".zshrc"])
    }

    @Test func aFileThatIsNotUTF8GetsTheBlockAndKeepsItsBytes() throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent(".zshrc")
        // A line in another encoding: "café" with one byte for its last letter.
        let before = Data("export PLACE='caf".utf8) + Data([0xE9]) + Data("'\n".utf8)
        try before.write(to: file)
        #expect(try ShellPath.addBlock(block, toStartupFile: file) == .written)
        #expect(try Data(contentsOf: file) == before + Data(("\n" + block).utf8))
        #expect(try ShellPath.addBlock(block, toStartupFile: file) == .alreadyThere)
        // And the check sees it there.
        let text = try #require(PathCheck.RealFiles().text(atPath: file.path))
        #expect(ShellPath.blockState(in: text, block: block) == .here)
    }

    @Test func aBlockThatWasIndentedIsLeftAloneAndGetsNoSecondOne() {
        let indented = "if true; then\n" + block.split(separator: "\n").map { "  " + $0 }.joined(separator: "\n") + "\nfi\n"
        #expect(ShellPath.blockState(in: indented, block: block) == .damaged)
        #expect(ShellPath.applying(block: block, to: indented) == nil)
        // The marker inside a line of the person's own is still none.
        #expect(ShellPath.blockState(in: "echo '\(ShellPath.blockBegin)'\n", block: block) == .none)
    }

    @Test func createsTheFileAndItsFolder() throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent(".config/fish/conf.d/duckdb.fish")
        let fishBlock = ShellPath.block(directory: helpers, for: .fish)
        #expect(try ShellPath.addBlock(fishBlock, toStartupFile: file) == .written)
        #expect(try String(contentsOf: file, encoding: .utf8) == fishBlock)
        #expect(try ShellPath.addBlock(fishBlock, toStartupFile: file) == .alreadyThere)
    }

    @Test func keepsContentPermissionsAndLeavesNothingBehind() throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent(".zshrc")
        try Data("export EDITOR=vim\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try ShellPath.addBlock(block, toStartupFile: file) == .written)
        #expect(try String(contentsOf: file, encoding: .utf8) == "export EDITOR=vim\n\n" + block)
        #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try ShellPath.addBlock(block, toStartupFile: file) == .alreadyThere)
        #expect(try String(contentsOf: file, encoding: .utf8) == "export EDITOR=vim\n\n" + block)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.url.path) == [".zshrc"])
    }

    @Test func aSymbolicLinkStaysOne() throws {
        let scratch = try Scratch()
        let dotfiles = try scratch.folder("dotfiles")
        let real = dotfiles.appendingPathComponent("zshrc")
        try Data("# mine\n".utf8).write(to: real)
        let link = scratch.url.appendingPathComponent(".zshrc")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(try ShellPath.addBlock(block, toStartupFile: link) == .written)
        #expect((try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType) == .typeSymbolicLink)
        #expect(try String(contentsOf: real, encoding: .utf8) == "# mine\n\n" + block)
    }

    /// A file with Windows line ends (an editor or a synced dotfiles folder did that), in
    /// which the block got them too. Everything before the block stays when it is replaced.
    @Test func aBlockInAFileWithWindowsLineEndsIsReplacedWhereItIsAndNothingElseIsLost() {
        let old = ShellPath.block(directory: "/Users/someone/Applications/DuckDB.app/Contents/Helpers/bin", for: .zsh)
        let content = ("export EDITOR=vim\nexport PAGER=less\n\n" + old + "alias ll='ls -l'\n").replacingOccurrences(of: "\n", with: "\r\n")
        let result = ShellPath.applying(block: block, to: content)
        #expect(result == "export EDITOR=vim\r\nexport PAGER=less\r\n\r\n" + block + "alias ll='ls -l'\r\n")
        // and the same block again is nothing to do
        #expect(ShellPath.applying(block: block, to: result ?? "") == nil)
    }

    @Test func appendedToAFileWithWindowsLineEnds() {
        #expect(ShellPath.applying(block: block, to: "export EDITOR=vim\r\n") == "export EDITOR=vim\r\n\n" + block)
        #expect(ShellPath.applying(block: block, to: "export EDITOR=vim\r\n\r\n") == "export EDITOR=vim\r\n\r\n" + block)
    }

    /// The opening marker somewhere in a line of the user's own (a note about it, say) is
    /// not a block.
    @Test func theMarkerInsideALineIsNotABlock() {
        let content = "echo 'see # >>> DuckDB.app >>> below'\nexport EDITOR=vim\n"
        #expect(ShellPath.applying(block: block, to: content) == content + "\n" + block)
    }

    /// Someone took the write permission off their startup file on purpose (so that
    /// installers leave it alone). Replacing the file would get around that: it is an error.
    @Test func aFileThatIsReadOnlyIsNotReplaced() throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent(".zshrc")
        try Data("export EDITOR=vim\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        #expect(throws: (any Error).self) { try ShellPath.addBlock(block, toStartupFile: file) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "export EDITOR=vim\n")
        #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o444)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.url.path) == [".zshrc"])
    }

    /// What else a file has besides its content: extended attributes (a tag, a note by a
    /// dotfiles tool), and other names (a hard link from a dotfiles folder).
    @Test func keepsExtendedAttributesAndHardLinks() throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent(".zshrc")
        try Data("export EDITOR=vim\n".utf8).write(to: file)
        #expect(setxattr(file.path, "org.example.note", "mine", 4, 0, 0) == 0)
        let other = scratch.url.appendingPathComponent("zshrc-in-dotfiles")
        try FileManager.default.linkItem(at: file, to: other)
        #expect(try ShellPath.addBlock(block, toStartupFile: file) == .written)
        #expect(getxattr(file.path, "org.example.note", nil, 0, 0, 0) == 4)
        #expect(try String(contentsOf: other, encoding: .utf8) == "export EDITOR=vim\n\n" + block)
        #expect(try String(contentsOf: file, encoding: .utf8) == "export EDITOR=vim\n\n" + block)
        // A block for another place, longer than this one, replaced: nothing of it is left over.
        let longer = ShellPath.block(directory: "/Users/someone-with-a-long-name/Applications/DuckDB.app/Contents/Helpers/bin", for: .zsh)
        try Data(("# mine\n" + longer).utf8).write(to: file)
        #expect(try String(contentsOf: other, encoding: .utf8) == "# mine\n" + longer)
        #expect(try ShellPath.addBlock(block, toStartupFile: file) == .written)
        #expect(try String(contentsOf: other, encoding: .utf8) == "# mine\n" + block)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.url.path).sorted() == [".zshrc", "zshrc-in-dotfiles"])
    }

    /// A link to a link, relative, as dotfiles tools make them.
    @Test func aChainOfRelativeLinksStaysOne() throws {
        let scratch = try Scratch()
        let dotfiles = try scratch.folder("dotfiles/zsh")
        let real = dotfiles.appendingPathComponent("zshrc")
        try Data("# mine\n".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(atPath: scratch.url.appendingPathComponent("dotfiles/current").path, withDestinationPath: "zsh/zshrc")
        let link = scratch.url.appendingPathComponent(".zshrc")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "dotfiles/current")
        #expect(try ShellPath.addBlock(block, toStartupFile: link) == .written)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "dotfiles/current")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: scratch.url.appendingPathComponent("dotfiles/current").path) == "zsh/zshrc")
        #expect(try String(contentsOf: real, encoding: .utf8) == "# mine\n\n" + block)
    }

    @Test func aFileThatIsNotTextIsNotTouched() throws {
        let scratch = try Scratch()
        let file = scratch.url.appendingPathComponent(".zshrc")
        let bytes = Data([0xff, 0xfe, 0x00, 0x41])
        try bytes.write(to: file)
        #expect(throws: (any Error).self) { try ShellPath.addBlock(block, toStartupFile: file) }
        #expect(try Data(contentsOf: file) == bytes)
    }
}

@Suite struct WhatTheAlertSays {
    @Test func namesTheOtherDuckDBTheFileTheDirectoryAndWhichOneWins() {
        let text = ShellPath.alertText(startupFile: "/Users/someone/.zshrc", directory: helpers,
                                       otherDuckDB: "/Users/someone/.local/bin/duckdb", homeDirectory: "/Users/someone")
        #expect(text == "Your PATH already has a duckdb: ~/.local/bin/duckdb.\n\nDuckDB can add one line to ~/.zshrc that puts /Applications/DuckDB.app/Contents/Helpers/bin at the front of your PATH. After that, typing duckdb in a new terminal window runs the DuckDB in this app; the other one stays where it is. To undo it, delete that line.")
    }

    @Test func tilde() {
        #expect(ShellPath.abbreviated("/Users/someone/.zshrc", homeDirectory: "/Users/someone/") == "~/.zshrc")
        #expect(ShellPath.abbreviated("/Users/someone", homeDirectory: "/Users/someone") == "~")
        #expect(ShellPath.abbreviated("/Users/someoneelse/.zshrc", homeDirectory: "/Users/someone") == "/Users/someoneelse/.zshrc")
    }
}

@Suite struct WhatTheMoveAlertSays {
    @Test func fromTheDiskImage() {
        #expect(InstallLocation.moveAlertText(fromDiskImage: true, destinationDirectory: "/Applications", existingVersion: nil, homeDirectory: "/Users/someone")
                == "DuckDB is running from its disk image. In the Applications folder it is still there after the disk image is gone, and it can keep itself up to date.")
    }

    @Test func fromADownloadFolder() {
        #expect(InstallLocation.moveAlertText(fromDiskImage: false, destinationDirectory: "/Applications", existingVersion: nil, homeDirectory: "/Users/someone")
                .hasPrefix("DuckDB is running from the place it was downloaded to. "))
    }

    @Test func saysWhenItGoesElsewhereAndWhenSomethingIsReplaced() {
        let text = InstallLocation.moveAlertText(fromDiskImage: true, destinationDirectory: "/Users/someone/Applications",
                                                 existingVersion: "2.0.0", homeDirectory: "/Users/someone")
        #expect(text.contains("\n\nIt will be put in ~/Applications."))
        #expect(text.hasSuffix("\n\nThe DuckDB that is already there (version 2.0.0) will be replaced."))
        #expect(InstallLocation.moveAlertText(fromDiskImage: true, destinationDirectory: "/Applications", existingVersion: "", homeDirectory: "/Users/someone")
                .hasSuffix("\n\nThe DuckDB that is already there will be replaced."))
    }
}

// MARK: - duckdb on the PATH: the program in Contents/Helpers/bin

/// A stand-in app around the real program (Sources/duckdb-path/duckdb-path.c, compiled here
/// with clang into the stand-in itself, a new file each time): the CLI is a script that
/// reports how it was called, and "open" is a script that notes its arguments.
private final class FakeInstall {
    let scratch: Scratch
    let app: URL
    let home: URL
    let opened: URL          // what the stand-in for /usr/bin/open was called with, one call per line
    let fakeOpen: URL
    var wrapper: URL { app.appendingPathComponent("Contents/Helpers/bin/duckdb") }
    var stamp: URL { home.appendingPathComponent("Library/Application Support/DuckDB/last-update-check") }

    init() throws {
        scratch = try Scratch()
        app = scratch.url.appendingPathComponent("Apps with space/DuckDB.app")
        home = try scratch.folder("home")
        // The real one always exists; the program relies on that and makes only its own folder.
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Library/Application Support"), withIntermediateDirectories: true)
        opened = scratch.url.appendingPathComponent("opened.txt")
        fakeOpen = scratch.url.appendingPathComponent("fake-open")
        let files = FileManager.default
        try files.createDirectory(at: app.appendingPathComponent("Contents/Helpers/bin"), withIntermediateDirectories: true)
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        compiler.arguments = ["-O1", "-o", wrapper.path, repository.appendingPathComponent("Sources/duckdb-path/duckdb-path.c").path]
        try compiler.run()
        compiler.waitUntilExit()
        guard compiler.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        try write("#!/bin/sh\nprintf 'cli'; for a in \"$@\"; do printf ' [%s]' \"$a\"; done; printf '\\n'\nif [ \"$1\" = --stdin ]; then /bin/cat; fi\nif [ \"$1\" = --exit ]; then exit \"$2\"; fi\n",
                  to: app.appendingPathComponent("Contents/Helpers/duckdb"))
        try write("#!/bin/sh\necho \"$*\" >> '\(opened.path)'\n", to: fakeOpen)
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    struct Result { var status: Int32; var output: String }

    /// Runs the script; with `terminal`, inside a pseudo-terminal (script(1)), as someone typing it.
    func run(_ arguments: [String] = [], terminal: Bool, input: String? = nil, extraEnvironment: [String: String] = [:],
             through path: String? = nil) throws -> Result {
        let process = Process()
        let command = path ?? wrapper.path
        if terminal {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
            process.arguments = ["-q", "/dev/null", command] + arguments
        } else {
            process.executableURL = URL(fileURLWithPath: command)
            process.arguments = arguments
        }
        var environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "DUCKDB_APP_TEST_OPEN": fakeOpen.path]
        environment.merge(extraEnvironment) { _, new in new }
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        if let input {
            let pipe = Pipe()
            process.standardInput = pipe
            try process.run()
            pipe.fileHandleForWriting.write(Data(input.utf8))
            try pipe.fileHandleForWriting.close()
        } else {
            process.standardInput = FileHandle.nullDevice
            try process.run()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        // The check is started in the background: give its note a moment to land.
        if terminal { usleep(300_000) }
        return Result(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    var openCalls: [String] {
        ((try? String(contentsOf: opened, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// The request is made in the background: wait (up to 5 s) until `count` of them have landed.
    func openCalls(waitingFor count: Int) -> [String] {
        for _ in 0..<50 where openCalls.count < count { usleep(100_000) }
        return openCalls
    }

    func setStampAge(hours: Double) throws {
        try FileManager.default.createDirectory(at: stamp.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: stamp.path) { try Data().write(to: stamp) }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-hours * 3600)], ofItemAtPath: stamp.path)
    }
}

@Suite struct DuckdbOnThePath {
    @Test func itIsTheCLI_argumentsInputAndExitStatus() throws {
        let install = try FakeInstall()
        #expect(try install.run(["-c", "select 'a b'", ""], terminal: false).output == "cli [-c] [select 'a b'] []\n")
        #expect(try install.run(["--stdin"], terminal: false, input: "from stdin\n").output == "cli [--stdin]\nfrom stdin\n")
        #expect(try install.run(["--exit", "7"], terminal: false).status == 7)
        #expect(try install.run([], terminal: false).status == 0)
    }

    @Test func noCheckWithoutATerminal() throws {
        let install = try FakeInstall()
        _ = try install.run(["-c", "select 1"], terminal: false)
        _ = try install.run([], terminal: false, input: "select 1;\n")
        usleep(300_000)
        #expect(install.openCalls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: install.stamp.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: install.home.appendingPathComponent("Library/Application Support").path).isEmpty)   // nothing written at all
    }

    @Test func atATerminalTheAppIsAskedOnce() throws {
        let install = try FakeInstall()
        let first = try install.run(["--version"], terminal: true)
        #expect(first.output.contains("cli [--version]"))
        #expect(install.openCalls(waitingFor: 1) == ["-n -g \(Paths.canonical(install.app.path)) --args --check-for-updates"])
        #expect(FileManager.default.fileExists(atPath: install.stamp.path))
        // Again right away: the stamp is fresh, nobody is asked.
        _ = try install.run(["--version"], terminal: true)
        #expect(install.openCalls.count == 1)
    }

    @Test func againOnlyAfter24Hours() throws {
        let install = try FakeInstall()
        try install.setStampAge(hours: 23)
        _ = try install.run([], terminal: true)
        #expect(install.openCalls.isEmpty)
        try install.setStampAge(hours: 25)
        _ = try install.run([], terminal: true)
        #expect(install.openCalls(waitingFor: 1).count == 1)
        // and the stamp is new again
        let age = Date().timeIntervalSince(try #require(FileManager.default.attributesOfItem(atPath: install.stamp.path)[.modificationDate] as? Date))
        #expect(age < 60)
    }

    @Test func switchedOffByTheEnvironment() throws {
        let install = try FakeInstall()
        let result = try install.run(["--version"], terminal: true, extraEnvironment: ["DUCKDB_APP_NO_UPDATE_CHECK": "1"])
        #expect(result.output.contains("cli [--version]"))
        #expect(install.openCalls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: install.stamp.path))
    }

    @Test func itKeepsTheNameItWasCalledBy() throws {
        // argv[0] is passed on untouched; the stand-in CLI prints $0, which for a script is its own path,
        // so this is checked with a CLI that is a link to /bin/echo... simply: the arguments arrive unchanged.
        let install = try FakeInstall()
        #expect(try install.run(["a b", "*", "$HOME", "--", "-x"], terminal: false).output == "cli [a b] [*] [$HOME] [--] [-x]\n")
    }

    @Test func aMissingCLIIsReportedNotHidden() throws {
        let install = try FakeInstall()
        try FileManager.default.removeItem(at: install.app.appendingPathComponent("Contents/Helpers/duckdb"))
        #expect(try install.run([], terminal: false).status == 127)
    }

    @Test func aStampInTheFutureDoesNotSilenceTheCheckForever() throws {
        let install = try FakeInstall()
        try install.setStampAge(hours: -48)          // a clock that was wrong once
        _ = try install.run([], terminal: true)
        #expect(install.openCalls(waitingFor: 1).count == 1)
    }

    @Test func reachedThroughASymbolicLink() throws {
        let install = try FakeInstall()
        let bin = try install.scratch.folder("local bin")
        let link = bin.appendingPathComponent("duckdb")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: install.wrapper)
        #expect(try install.run(["x"], terminal: false, through: link.path).output == "cli [x]\n")
        // a relative link, as `ln -s ../Apps.../duckdb` makes
        let relative = bin.appendingPathComponent("duckdb2")
        try FileManager.default.createSymbolicLink(atPath: relative.path, withDestinationPath: "../Apps with space/DuckDB.app/Contents/Helpers/bin/duckdb")
        #expect(try install.run(["y"], terminal: false, through: relative.path).output == "cli [y]\n")
    }

    @Test func theAppThatIsOpenedIsTheOneTheScriptIsIn() throws {
        let install = try FakeInstall()
        _ = try install.run([], terminal: true)
        let argument = try #require(install.openCalls(waitingFor: 1).first?.components(separatedBy: " --args").first?.dropFirst("-n -g ".count))
        #expect(String(argument) == Paths.canonical(install.app.path))
    }
}

/// The app's own folders under Library are for their owner only, also those an earlier version made open.
@Suite struct TheAppsOwnFoldersArePrivate {
    private func mode(_ url: URL) -> Int { ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber)?.intValue ?? -1 }

    @Test func aFolderIsMadeForItsOwnerOnlyAndAnOpenOneIsClosed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("private-folder-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Made new, with what leads to it.
        let new = root.appendingPathComponent("Library/Application Support/DuckDB")
        #expect(PrivateFolder.keep(new) && mode(new) == 0o700)
        // One that an earlier version made, open to all: closed, and what is in it stays.
        let old = root.appendingPathComponent("Caches")
        try FileManager.default.createDirectory(at: old.appendingPathComponent("results"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try Data("kept".utf8).write(to: old.appendingPathComponent("results/store"))
        #expect(mode(old) == 0o755)
        #expect(PrivateFolder.keep(old) && mode(old) == 0o700)
        #expect(try String(contentsOf: old.appendingPathComponent("results/store"), encoding: .utf8) == "kept")
        // Already private, also more closed than that: untouched.
        #expect(chmod(old.path, 0o500) == 0 && PrivateFolder.keep(old) && mode(old) == 0o500)
        #expect(chmod(old.path, 0o700) == 0)
        // What is no folder is left alone: a file, and a link (to a folder that is not the app's).
        let file = root.appendingPathComponent("file")
        try Data().write(to: file)
        #expect(chmod(file.path, 0o644) == 0 && !PrivateFolder.keep(file) && mode(file) == 0o644)
        let elsewhere = root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        #expect(!PrivateFolder.keep(link) && mode(elsewhere) == 0o755)
    }
}
