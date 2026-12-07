// What happens around the first window, when there is reason to: before it, the offer to
// move the app to the Applications folder; after it, `duckdb` on the shell PATH. The
// decisions behind both are in Sources/LauncherCore, without any user interface, and are
// unit-tested there.
import AppKit
import DiskArbitration
import LauncherCore

// MARK: - alerts before there is a window

@MainActor
enum Alerts {
    /// Shows the alert in front of other applications' windows: at launch the app has no
    /// window of its own yet that would bring it there.
    static func run(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        alert.window.level = .floating
        // Once more when the alert is up: an app that has only just started is not always
        // let to the front on the first request.
        RunLoop.main.perform(inModes: [.modalPanel]) {
            MainActor.assumeIsolated {
                NSApp.activate(ignoringOtherApps: true)
                alert.window.makeKeyAndOrderFront(nil)
            }
        }
        return alert.runModal()
    }
}

// MARK: - where things are, and the switches for testing

enum Surroundings {
    static let environment = ProcessInfo.processInfo.environment

    /// The account's home directory as the system has it.
    static var accountHome: String {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir { return String(cString: dir) }
        return NSHomeDirectory()
    }

    /// The home directory in effect. It differs from the account's only when the environment
    /// says so (CFFIXED_USER_HOME or HOME pointing elsewhere), which is how the end-to-end
    /// tests keep away from the real startup files.
    static var home: String {
        for key in ["CFFIXED_USER_HOME", "HOME"] {
            if let value = environment[key], value.hasPrefix("/") { return value }
        }
        return accountHome
    }

    static var homeIsIsolated: Bool {
        Paths.canonical(home) != Paths.canonical(accountHome)
    }

    /// The account's login shell: where the environment of the app's windows comes from.
    static var loginShell: String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell { return String(cString: shell) }
        return environment["SHELL"] ?? "/bin/zsh"
    }

    /// Contents/Helpers/duckdb, the DuckDB command line client. (Not Contents/MacOS: on a
    /// case-insensitive volume `duckdb` and the app's own `DuckDB` are the same name.) Beside
    /// it is only bin/duckdb, the program that is on the shell PATH and becomes this one.
    static var cliURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/duckdb") }

    // For tests only (docs/DEVELOPING.md, "Testing the questions at launch"):
    //   DUCKDB_APP_SKIP_MOVE_OFFER=1          do not offer the move
    //   DUCKDB_APP_MOVE_DESTINATION=<dir>     move there instead of to an Applications folder
    //   DUCKDB_APP_MOVE_ANSWER=move|notnow    answer the move alert without showing it; only
    //                                         together with DUCKDB_APP_MOVE_DESTINATION
    //   DUCKDB_APP_PATH_ANSWER=add|notnow     answer the PATH question without showing it; only
    //                                         when the home directory is not the account's
    //   DUCKDB_APP_TEST_INPUT=<lines>         typed into the first window, line by line, once
    //                                         duckdb has shown its prompt, one line every
    //                                         DUCKDB_APP_TEST_INPUT_DELAY seconds (default 1);
    //                                         a line "!snapshot <file>" is not typed but
    //                                         draws the window into that PNG file, a line
    //                                         "!menu <title>" chooses that menu item
    //   DUCKDB_APP_TEST_QUIT_AFTER=<seconds>  quit that long after the first window, as ⌘Q does; only
    //                                         when the home directory is not the account's
    //   DUCKDB_APP_TEST_CHECK_NOW=1           look for an update right after launch
    // None of them can make the app write to the real Applications folders or to the real
    // startup files without the person at the screen being asked.
    static var skipMoveOffer: Bool { environment["DUCKDB_APP_SKIP_MOVE_OFFER"] == "1" }
    static var moveDestinationOverride: URL? {
        guard let dir = environment["DUCKDB_APP_MOVE_DESTINATION"], dir.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: dir, isDirectory: true)
    }
    static var moveAnswer: String? { moveDestinationOverride == nil ? nil : environment["DUCKDB_APP_MOVE_ANSWER"] }
    static var pathAnswer: String? { homeIsIsolated ? environment["DUCKDB_APP_PATH_ANSWER"] : nil }
    static var testInput: [String] {
        (environment["DUCKDB_APP_TEST_INPUT"] ?? "").split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }
    /// DUCKDB_APP_TEST_CHECK_NOW=1: look for an update right after launch, quietly, as the
    /// app's own schedule does when a look is due (release/test-update-local.sh).
    static var testCheckNow: Bool { environment["DUCKDB_APP_TEST_CHECK_NOW"] == "1" }
    /// DUCKDB_APP_TEST_QUIT_AFTER=<seconds>: Quit is chosen that long after the first window is up, as the menu
    /// item and ⌘Q choose it; only honoured when the home directory is not the account's. How long the quit
    /// took is in the quit log of that home (`QuitClock`).
    static var testQuitAfter: TimeInterval? {
        homeIsIsolated ? environment["DUCKDB_APP_TEST_QUIT_AFTER"].flatMap(TimeInterval.init) : nil
    }
    static var testInputDelay: TimeInterval {
        environment["DUCKDB_APP_TEST_INPUT_DELAY"].flatMap(TimeInterval.init).map { max(0.1, $0) } ?? 1
    }

    /// What a copy started by this one inherits of the above.
    static var testEnvironmentToPassOn: [String: String] {
        guard moveDestinationOverride != nil else { return [:] }
        return environment.filter {
            ["CFFIXED_USER_HOME", "HOME", "ZDOTDIR", "DUCKDB_APP_PATH_ANSWER", "DUCKDB_APP_TEST_INPUT", "DUCKDB_APP_TEST_INPUT_DELAY"].contains($0.key)
        }
    }
}

// MARK: - a timeline, for measuring

/// DUCKDB_APP_TEST_TIMELINE=<file>: the app notes when things happen (milliseconds since the
/// process was started, a tab, what) and writes the notes to that file when it quits and at
/// the test line "!timeline". Without the variable nothing is noted and nothing is written.
/// scripts/perf has what reads the file (docs/DEVELOPING.md, "Measuring how fast the window is").
enum Timeline {
    static let path: String? = {
        guard let path = Surroundings.environment["DUCKDB_APP_TEST_TIMELINE"], path.hasPrefix("/") else { return nil }
        return path
    }()
    static let isOn = path != nil
    private static let lock = NSLock()
    nonisolated(unsafe) private static var notes: [(Double, String)] = []
    /// When the kernel started this process (before dyld, before main).
    private static let processStart: Double = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return Date().timeIntervalSince1970 }
        let started = info.kp_proc.p_starttime
        return Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000
    }()

    static func note(_ what: @autoclosure () -> String) {
        guard isOn else { return }
        let now = (Date().timeIntervalSince1970 - processStart) * 1000
        lock.lock()
        notes.append((now, what()))
        lock.unlock()
    }

    /// How much memory the app has in use (its physical footprint, as Activity Monitor has it).
    static func noteMemory() {
        guard isOn else { return }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        if result == KERN_SUCCESS { note("memory \(info.phys_footprint / 1_048_576) MB") }
    }

    static func write() {
        noteMemory()
        guard let path else { return }
        lock.lock()
        let text = notes.map { String(format: "%.3f\t%@\n", $0.0, $0.1) }.joined()
        lock.unlock()
        try? Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    /// Notes every time the main thread was held up for more than `threshold` seconds (a
    /// timer that should fire every few milliseconds, and how late it was).
    @MainActor static func watchTheMainThread(threshold: TimeInterval = 0.010) {
        guard isOn, heartbeat == nil else { return }
        let interval: TimeInterval = 0.004
        var expected = Date().timeIntervalSince1970 + interval
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(0))
        timer.setEventHandler {
            let now = Date().timeIntervalSince1970
            let late = now - expected
            if late > threshold { note(String(format: "stall %.1f", late * 1000)) }
            expected = now + interval
        }
        timer.resume()
        heartbeat = timer
    }
    @MainActor private static var heartbeat: DispatchSourceTimer?
}

// MARK: - App Translocation

/// A downloaded app that is opened before it was moved runs from a temporary read-only copy
/// of its folder. The two functions that tell (and tell where the app really is) are in the
/// Security framework but not in its headers, so they are looked up by name, as LetsMove does.
enum Translocation {
    private typealias IsTranslocated = @convention(c) (CFURL, UnsafeMutablePointer<Bool>, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Bool
    private typealias OriginalPath = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
    private static let security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY)

    static func isTranslocated(_ url: URL) -> Bool {
        if let security, let symbol = dlsym(security, "SecTranslocateIsTranslocatedURL") {
            let function = unsafeBitCast(symbol, to: IsTranslocated.self)
            var result = false
            if function(url as CFURL, &result, nil) { return result }
        }
        return InstallLocation.looksTranslocated(url.path)
    }

    /// Where the translocated app really is (on the disk image, in Downloads); nil when unknown.
    static func originalURL(of url: URL) -> URL? {
        guard let security, let symbol = dlsym(security, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        let function = unsafeBitCast(symbol, to: OriginalPath.self)
        return function(url as CFURL, nil)?.takeRetainedValue() as URL?
    }
}

// MARK: - "Move DuckDB to the Applications folder?"

@MainActor
enum MoveOffer {
    /// Asks, when the app runs from the disk image or from where it was downloaded to. Returns
    /// true when the app was moved and the copy started: this instance is then on its way out.
    static func runIfNeeded() -> Bool {
        guard !Surroundings.skipMoveOffer else { return false }
        let bundle = Bundle.main.bundleURL
        let translocated = Translocation.isTranslocated(bundle)
        let readOnly = (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
        let facts = InstallLocation.Facts(bundlePath: bundle.path, homeDirectory: Surroundings.home,
                                          isTranslocated: translocated, volumeIsReadOnly: readOnly)
        guard InstallLocation.shouldOfferMove(facts) else { return false }

        // Where the app really is: for a translocated one, the place it was translocated from.
        let original = translocated ? (Translocation.originalURL(of: bundle) ?? bundle) : bundle
        // The disk image it came on, if that is where it is: ejected after a move.
        let volume = (try? original.resourceValues(forKeys: [.volumeURLKey]).volume)?.path
        let imageVolume = volume.flatMap { InstallLocation.bundle(original.path, isAtTopOfVolume: $0) && isDiskImage($0) ? $0 : nil }
        let candidates = Surroundings.moveDestinationOverride.map { [$0] }
            ?? [URL(fileURLWithPath: "/Applications", isDirectory: true),
                URL(fileURLWithPath: Surroundings.home, isDirectory: true).appendingPathComponent("Applications", isDirectory: true)]
        guard let directory = InstallLocation.destinationDirectory(candidates: candidates) else {
            NSLog("DuckDB: no Applications folder can be written to; not offering to move")
            return false
        }
        let destination = directory.appendingPathComponent(bundle.lastPathComponent)
        var existingVersion: String?
        if FileManager.default.fileExists(atPath: destination.path) {
            existingVersion = Bundle(url: destination)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        }
        NSLog("DuckDB: running from %@%@; offering to move to %@", original.path, translocated ? " (translocated)" : "", directory.path)
        // A DuckDB.app that is open from the destination has to quit before it is replaced,
        // and the sessions in its windows end with it: the question says so.
        let runningAtDestination = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").filter {
            $0.processIdentifier != getpid() && $0.bundleURL?.resolvingSymlinksInPath().path == destination.resolvingSymlinksInPath().path
        }

        let move: Bool
        if let answer = Surroundings.moveAnswer {
            move = answer == "move"
            NSLog("DuckDB: the move was answered by DUCKDB_APP_MOVE_ANSWER: %@", answer)
        } else {
            let alert = NSAlert()
            alert.messageText = InstallLocation.moveAlertTitle
            alert.informativeText = InstallLocation.moveAlertText(
                fromDiskImage: imageVolume != nil || readOnly,
                destinationDirectory: directory.path, existingVersion: existingVersion, homeDirectory: Surroundings.home)
            if !runningAtDestination.isEmpty {
                alert.informativeText += "\n\nThe \(AppIdentity.name) that is open now will be closed first; what is running in its windows ends."
            }
            alert.addButton(withTitle: "Move to Applications")
            alert.addButton(withTitle: "Not Now")
            move = Alerts.run(alert) == .alertFirstButtonReturn
        }
        guard move else { return false }

        for other in runningAtDestination {
            other.terminate()
            let deadline = Date().addingTimeInterval(3)
            while !other.isTerminated && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        }

        let installed: URL
        do {
            installed = try InstallLocation.install(source: bundle, into: directory)
        } catch {
            NSLog("DuckDB: could not move to %@: %@", directory.path, error.localizedDescription)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "\(AppIdentity.name) could not be moved to the Applications folder"
            alert.informativeText = error.localizedDescription + "\n\nIt will run from where it is. You can drag it to Applications yourself."
            alert.addButton(withTitle: "OK")
            _ = Alerts.run(alert)
            return false
        }
        NSLog("DuckDB: installed at %@", installed.path)

        // Start the copy as an instance of its own (this one has the same bundle id and is
        // still running), then leave.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        let passOn = Surroundings.testEnvironmentToPassOn
        if !passOn.isEmpty { configuration.environment = passOn }
        NSWorkspace.shared.openApplication(at: installed, configuration: configuration) { _, error in
            let problem = error?.localizedDescription
            Task { @MainActor in
                if let problem { NSLog("DuckDB: the moved copy did not start: %@", problem) }
                if let imageVolume { eject(imageVolume) }
                QuitLog.terminating("the copy in Applications was started in this one's place")
                NSApp.terminate(nil)
            }
        }
        return true
    }

    /// Whether the volume is a mounted disk image (and not, say, an external disk).
    private static func isDiskImage(_ volumePath: String) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, URL(fileURLWithPath: volumePath) as CFURL),
              let description = DADiskCopyDescription(disk) as? [String: Any] else { return false }
        return description[kDADiskDescriptionDeviceModelKey as String] as? String == "Disk Image"
    }

    /// Ejects the disk image the app came from, once this instance has left it: a small
    /// detached helper tries for a few seconds and gives up quietly if the image is in use.
    private static func eject(_ volumePath: String) {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", "for i in 1 2 3 4 5; do sleep 1; /usr/bin/hdiutil detach \"$1\" -quiet 2>/dev/null && exit 0; done; exit 0", "sh", volumePath]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try? helper.run()
    }
}

// MARK: - duckdb on the shell PATH

@MainActor
enum PathSetup {
    private enum Key {
        static let suppressed = "PathOfferSuppressed"
        static let declinedVersion = "PathOfferDeclinedVersion"
        static let knownDirectory = "PathKnownDirectory"
    }

    private static var sequence = PathCheckSequence()
    private static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    /// What is looked at: where the app is, the login shell's name, and the PATH of the
    /// environment the login shell gave, if it gave one. No shell is run for this.
    private static var surroundings: PathCheck.Surroundings {
        let bundle = Bundle.main.bundleURL
        let shell = SessionEnvironment.current?.ofTheShell
        return PathCheck.Surroundings(
            bundlePath: bundle.path, homeDirectory: Surroundings.home, isTranslocated: Translocation.isTranslocated(bundle),
            shellPath: Surroundings.loginShell, zdotdir: SessionEnvironment.current?.zdotdirOfTheShell ?? Surroundings.environment["ZDOTDIR"],
            xdgConfigHome: shell?["XDG_CONFIG_HOME"] ?? Surroundings.environment["XDG_CONFIG_HOME"],
            loginPath: shell?["PATH"].map(ShellPath.pathEntries))
    }

    /// The app's DuckDB windows (tabs are windows), and one of them a question can be asked
    /// on: the one in front if it is on the screen and has no sheet of its own.
    private static var terminalWindows: [NSWindow] { NSApp.windows.filter { $0.delegate is TerminalWindowController || $0.delegate is DatabaseWindowController } }
    private static var windowForAQuestion: NSWindow? {
        let free = terminalWindows.filter { $0.isVisible && !$0.isMiniaturized && $0.attachedSheet == nil }
        return free.first { $0.isKeyWindow } ?? free.first { $0.isMainWindow } ?? free.first
    }

    /// Opens the first window (`then`), and afterwards, once in this run of the app, sees to
    /// `duckdb` in the person's own shell: when the window has been up for a moment and the
    /// login shell's environment is there, the startup files and the usual places are read
    /// on a background thread (PathCheck: no shell is run), and then: nothing, the app's
    /// three lines written without a question, or the question, on the window. (This is
    /// about `duckdb` typed in the user's own terminal; the app's windows do not depend on it.)
    static func runIfNeeded(then: @escaping @MainActor () -> Void) {
        then()
        let defaults = UserDefaults.standard
        let bundle = Bundle.main.bundleURL
        let situation = ShellPath.Situation(
            bundlePath: bundle.path, homeDirectory: Surroundings.home, isTranslocated: Translocation.isTranslocated(bundle),
            appVersion: version, suppressed: defaults.bool(forKey: Key.suppressed),
            declinedVersion: defaults.string(forKey: Key.declinedVersion), knownOnPathDirectory: defaults.string(forKey: Key.knownDirectory))
        guard ShellPath.shouldLook(situation) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + PathCheckSequence.delayAfterTheFirstWindow) {
            if sequence.theFirstWindowHasBeenUp(openWindows: terminalWindows.count) { look() }
        }
        SessionEnvironment.current?.whenTheShellHasAnswered {
            if sequence.theEnvironmentIsThere() { look() }
        }
    }

    private static func look() {
        let surroundings = surroundings
        Timeline.note("path: looking")
        DispatchQueue.global(qos: .utility).async {
            let finding = PathCheck.look(surroundings)
            DispatchQueue.main.async { MainActor.assumeIsolated { act(on: finding) } }
        }
    }

    private static func act(on finding: PathCheck.Finding) {
        guard case .found(let found) = finding else {
            _ = sequence.looked(.nothing(settled: false), openWindows: 0, windowIsFree: false)
            return
        }
        let action = PathCheck.action(for: found)
        let next = sequence.looked(action, openWindows: terminalWindows.count, windowIsFree: windowForAQuestion != nil || Surroundings.pathAnswer != nil)
        if next != .askLater { Timeline.note("path: looked: \(action), then \(next)") }
        switch next {
        case .nothing:
            if let definition = found.definition, found.block == .none {
                NSLog("DuckDB: %@ defines %@ duckdb of its own; leaving the PATH alone", definition.file, definition.kind == .alias ? "an alias" : "a function")
            }
        case .noteSettled:
            UserDefaults.standard.set(found.directory, forKey: Key.knownDirectory)
        case .write:
            _ = write(found)
        case .ask(let other):
            ask(found, other: other)
        case .askLater:
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { act(on: finding) }
        }
    }

    /// Writes the block. Returns false (and has logged why) when the file could not be changed.
    private static func write(_ found: PathCheck.Found) -> Bool {
        do {
            let outcome = try ShellPath.addBlock(ShellPath.block(directory: found.directory, for: found.shell), toStartupFile: URL(fileURLWithPath: found.file))
            UserDefaults.standard.set(found.directory, forKey: Key.knownDirectory)
            NSLog("DuckDB: %@ at the front of the PATH in %@ (%@)", found.directory, found.file,
                  outcome == .written ? (found.block == .elsewhere ? "the lines were for another place" : "added") : "was already there")
            Timeline.note("path: written")
            return true
        } catch {
            NSLog("DuckDB: could not add %@ to the PATH in %@: %@", found.directory, found.file, error.localizedDescription)
            // Not again at every launch: the next attempt is with the next version.
            UserDefaults.standard.set(version, forKey: Key.declinedVersion)
            return false
        }
    }

    /// The question, as a sheet on the window in front. The person may be in the middle of
    /// typing a statement there: the app does not come to the front for it, no key says
    /// "Add to PATH" (PathQuestion has the keys), and for a moment after it has appeared
    /// its buttons take nothing at all.
    private static func ask(_ found: PathCheck.Found, other: String) {
        if let answer = Surroundings.pathAnswer {
            NSLog("DuckDB: the PATH question (other duckdb: %@) was answered by DUCKDB_APP_PATH_ANSWER: %@", other, answer)
            answered(found, answer == "add" ? .add : .notNow(doNotAskAgain: false), on: nil)
            return
        }
        guard let host = windowForAQuestion, (NSApp.delegate as? AppDelegate)?.workbench.quitGate.allows("path question") != false else {      // UI-MODE HOOK: not while the app quits
            sequence.answered()
            return
        }
        let alert = NSAlert()
        alert.messageText = ShellPath.alertTitle
        alert.informativeText = ShellPath.alertText(startupFile: found.file, directory: found.directory, otherDuckDB: other, homeDirectory: Surroundings.home)
        let add = alert.addButton(withTitle: PathQuestion.add)
        let notNow = alert.addButton(withTitle: PathQuestion.notNow)
        add.keyEquivalent = PathQuestion.addKey
        notNow.keyEquivalent = PathQuestion.notNowKey
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = PathQuestion.doNotAskAgain
        let controls = [add, notNow, alert.suppressionButton].compactMap { $0 }
        controls.forEach { $0.isEnabled = false }
        let shown = Date()
        final class Watch { var closing: NSObjectProtocol? }
        let watch = Watch()
        alert.beginSheetModal(for: host) { response in
            if let closing = watch.closing { NotificationCenter.default.removeObserver(closing) }
            var answer = PathQuestion.Answer.unanswered
            if PathQuestion.takesAnswers(shownFor: Date().timeIntervalSince(shown)) {
                if response == .alertFirstButtonReturn { answer = .add }
                if response == .alertSecondButtonReturn { answer = .notNow(doNotAskAgain: alert.suppressionButton?.state == .on) }
            }
            Timeline.note("path: question answered: \(answer)")
            answered(found, answer, on: host)
        }
        // No button has the keyboard, so that Space presses none.
        alert.window.makeFirstResponder(nil)
        Timeline.note("path: question shown on \(host.title.debugDescription); keys: add \(add.keyEquivalent.debugDescription), not now \(notNow.keyEquivalent.debugDescription); "
                      + "first responder \(alert.window.firstResponder === alert.window ? "none" : String(describing: alert.window.firstResponder)); app \(NSApp.isActive ? "active" : "not active")")
        DispatchQueue.main.asyncAfter(deadline: .now() + PathQuestion.holdOff) {
            controls.forEach { $0.isEnabled = true }
        }
        // The window closes under the question (its DuckDB ended, the app quits): the
        // question goes with it, unanswered.
        watch.closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: host, queue: .main) { _ in
            MainActor.assumeIsolated {
                if host.attachedSheet === alert.window { host.endSheet(alert.window, returnCode: .abort) }
            }
        }
    }

    private static func answered(_ found: PathCheck.Found, _ answer: PathQuestion.Answer, on host: NSWindow?) {
        sequence.answered()
        if answer == .add, !write(found) {
            let shell = found.shell
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "duckdb could not be added to your PATH"
            alert.informativeText = "\(ShellPath.abbreviated(found.file, homeDirectory: Surroundings.home)) could not be changed.\n\nYou can add this line to it yourself:\n\(ShellPath.pathLine(directory: found.directory, for: shell))"
            alert.addButton(withTitle: "OK")
            if let host, host.isVisible { alert.beginSheetModal(for: host) { _ in } }
        }
        switch PathQuestion.record(after: answer) {
        case .nothing: break
        case .suppressed: UserDefaults.standard.set(true, forKey: Key.suppressed)
        case .declined: UserDefaults.standard.set(version, forKey: Key.declinedVersion)
        }
    }

    // MARK: for the Settings window

    /// Where the block would go, and what it would put on the PATH.
    struct Target {
        let shell: ShellPath.Shell
        let file: URL
        let directory: String
    }

    /// What `duckdb` in the user's shell is, as the Settings window says it.
    enum State {
        /// The app is not in an Applications folder: an entry pointing here would not last.
        case notInstalled
        /// The login shell is not zsh, bash or fish.
        case unknownShell(String)
        case ours(Target)
        /// The app's lines in the startup file were edited; they are the person's now.
        case edited(Target)
        /// The app's lines are for another place (the app was moved, or another copy wrote them).
        case elsewhere(Target)
        /// The shell has an alias or a function `duckdb`. `blockIsThere`: the app's lines are in place.
        case defined(PathCheck.ShellDefinition, Target, blockIsThere: Bool)
        case missing(Target)
        case another(String, Target)

        var canAdd: Bool {
            switch self {
            case .missing, .another, .elsewhere: return true
            case .defined(_, _, let blockIsThere): return !blockIsThere
            default: return false
            }
        }

        var summary: String {
            switch self {
            case .notInstalled: return "Move \(AppIdentity.name) to the Applications folder first; then duckdb can be put on your shell PATH."
            case .unknownShell(let shell): return "Your login shell (\(shell)) is not one this app knows how to set up (zsh, bash, fish)."
            case .ours: return "duckdb in your shell is this app's."
            case .edited(let target): return "The lines marked DuckDB.app in \(ShellPath.abbreviated(target.file.path, homeDirectory: Surroundings.home)) were changed by hand; the app leaves them alone."
            case .elsewhere: return "duckdb in your shell is set up for a copy of this app in another place."
            case .defined(let definition, _, _):
                return "Your shell has \(definition.kind == .alias ? "an alias" : "a function") duckdb of its own (\(ShellPath.abbreviated(definition.file, homeDirectory: Surroundings.home))); that is what typing duckdb runs."
            case .missing: return "duckdb is not on your shell PATH."
            case .another(let other, _): return "Another duckdb comes first in your shell: \(ShellPath.abbreviated(other, homeDirectory: Surroundings.home))"
            }
        }

        var note: String {
            switch self {
            case .ours(let target), .missing(let target), .another(_, let target), .elsewhere(let target), .defined(_, let target, _):
                let file = ShellPath.abbreviated(target.file.path, homeDirectory: Surroundings.home)
                if case .ours = self { return "To undo, delete the three lines marked DuckDB.app from \(file)." }
                if case .elsewhere = self { return "Changes the three marked lines in \(file) so that they put this app's duckdb first." }
                if case .defined(_, _, let blockIsThere) = self {
                    return blockIsThere ? "" : "Adding three marked lines to \(file) puts this app's duckdb first on the PATH; the shell's own duckdb still wins."
                }
                return "Adds three marked lines to \(file), which put this app's duckdb first. To undo, delete them."
            default:
                return ""
            }
        }
    }

    /// Looks now (the startup files and the usual places, on a background thread; no shell
    /// is run), whatever was answered at an earlier launch.
    static func currentState(_ done: @escaping @MainActor (State) -> Void) {
        let surroundings = surroundings
        DispatchQueue.global(qos: .userInitiated).async {
            let finding = PathCheck.look(surroundings)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(state(for: finding)) } }
        }
    }

    private static func state(for finding: PathCheck.Finding) -> State {
        switch finding {
        case .notInstalled: return .notInstalled
        case .unknownShell(let shell): return .unknownShell(shell)
        case .found(let found):
            let target = Target(shell: found.shell, file: URL(fileURLWithPath: found.file), directory: found.directory)
            if let definition = found.definition { return .defined(definition, target, blockIsThere: found.block == .here || found.block == .damaged) }
            switch found.block {
            case .here: return .ours(target)
            case .damaged: return .edited(target)
            case .elsewhere: return .elsewhere(target)
            case .none: break
            }
            if found.isFirstOnLoginPath { return .ours(target) }
            if let other = found.other { return .another(other, target) }
            return .missing(target)
        }
    }

    /// Writes the block. Returns nil, or what went wrong.
    static func add(_ state: State) -> String? {
        let target: Target
        switch state {
        case .missing(let t), .another(_, let t), .elsewhere(let t), .defined(_, let t, _): target = t
        default: return nil
        }
        do {
            _ = try ShellPath.addBlock(ShellPath.block(directory: target.directory, for: target.shell), toStartupFile: target.file)
            UserDefaults.standard.set(target.directory, forKey: Key.knownDirectory)
            NSLog("DuckDB: %@ at the front of the PATH in %@ (asked for in Settings)", target.directory, target.file.path)
            return nil
        } catch {
            return "\(ShellPath.abbreviated(target.file.path, homeDirectory: Surroundings.home)) could not be changed: \(error.localizedDescription)\n\nYou can add this line to it yourself:\n\(ShellPath.pathLine(directory: target.directory, for: target.shell))"
        }
    }
}
