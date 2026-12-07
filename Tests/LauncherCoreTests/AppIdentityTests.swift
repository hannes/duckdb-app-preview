// What the app is called and what it says its version is (Sources/LauncherCore/AppIdentity.swift).
import Foundation
import Testing
@testable import LauncherCore

@Suite struct TheAppsNameAndVersion {
    @Test func theNameIsDuckDBWhereverTheAppSaysIt() {
        #expect(AppIdentity.name == "DuckDB" && AppIdentity.bundleName == "DuckDB.app")
        #expect(InstallLocation.moveAlertTitle == "Move DuckDB to the Applications folder?" && CloseQuestion.quitTitle == "Quit DuckDB?")
        #expect(ShellPath.blockBegin == "# >>> DuckDB.app >>>" && ShellPath.blockEnd == "# <<< DuckDB.app <<<")
        #expect(ShellPath.block(directory: "/Applications/DuckDB.app/Contents/Helpers/bin", for: .zsh)
            == "# >>> DuckDB.app >>> added by DuckDB.app so that `duckdb` runs the DuckDB inside it; delete these three lines to undo\n"
            + "export PATH='/Applications/DuckDB.app/Contents/Helpers/bin':\"$PATH\"\n# <<< DuckDB.app <<<\n")
    }

    /// The app has a version of its own (0.1.0) and a build that is one running number (18);
    /// the DuckDB inside is said beside them and is neither. Up to build 2.0.1.17 the version
    /// was DuckDB's and the build was that version and a counter. Where both are said, the
    /// app goes by its bundle's name: the DuckDB inside has the same word.
    @Test func theAppSaysItsOwnVersionAndTheDuckDBInsideBesideIt() {
        #expect(AppIdentity.versionLine(version: "0.1.0", build: "18", duckdb: "2.0.1") == "DuckDB.app 0.1.0 (18), with DuckDB 2.0.1 inside")
        #expect(AppIdentity.versionLine(version: "0.1.0", build: "18", duckdb: "v2.1.0") == "DuckDB.app 0.1.0 (18), with DuckDB 2.1.0 inside")
        // A build that does not record which DuckDB it has says nothing about it: never the app's version in its place.
        #expect(AppIdentity.versionLine(version: "0.1.0", build: "18", duckdb: nil) == "DuckDB.app 0.1.0 (18)")
        #expect(AppIdentity.versionLine(version: "0.1.0", build: "18", duckdb: "") == "DuckDB.app 0.1.0 (18)")
        #expect(AppIdentity.versionAndBuild(version: "0.1.0", build: "18") == "0.1.0 (18)")
        #expect(AppIdentity.versionAndBuild(version: "0.1.0", build: nil) == "0.1.0" && AppIdentity.versionAndBuild(version: nil, build: nil) == "?")
        // What an installed copy of the old scheme says, read by the same code.
        #expect(AppIdentity.versionAndBuild(version: "2.0.1", build: "2.0.1.17") == "2.0.1 (2.0.1.17)")
    }

    /// "Not Now" holds until the app's version is another one: the same or not, never older or
    /// newer, so the step from 2.0.1 (DuckDB's version, as the app's was) to 0.1.0 is a change like any other.
    @Test func aDeclinedOfferComesBackWhenTheVersionIsAnotherOneWhicheverWay() {
        func looks(app: String, declined: String?) -> Bool {
            ShellPath.shouldLook(ShellPath.Situation(bundlePath: "/Applications/DuckDB.app", homeDirectory: "/Users/someone", isTranslocated: false,
                                                     appVersion: app, suppressed: false, declinedVersion: declined, knownOnPathDirectory: nil))
        }
        #expect(!looks(app: "0.1.0", declined: "0.1.0"))
        #expect(looks(app: "0.1.0", declined: "2.0.1") && looks(app: "0.1.1", declined: "0.1.0") && looks(app: "0.1.0", declined: nil))
    }

    /// Lines in a startup file that are marked for something else are the person's own: not
    /// taken for the app's block, not changed; the app's block is added after them.
    @Test func linesWithOtherMarksAreNotTheApps() {
        let other = "# >>> Other.app >>> added by something else\nexport PATH='/Applications/Other.app/Contents/Helpers/bin':\"$PATH\"\n# <<< Other.app <<<\n"
        let block = ShellPath.block(directory: "/Applications/DuckDB.app/Contents/Helpers/bin", for: .zsh)
        #expect(ShellPath.blockState(in: other, block: block) == .none)
        #expect(ShellPath.applying(block: block, to: other) == other + "\n" + block)
    }
}
