// What a window's sessions had besides their texts, kept with the tabs and brought back when
// the window opens again: the databases that were attached, and each tab's database and
// schema in use. Without it the queries of the last session fail after a relaunch, because
// what they name is not there.
//
// The state is the engine's (`Session.captureState()`, a `SessionState` per tab, captured
// whenever `Session.stateRevision` has moved) and so is putting it back (`Instance.restore`,
// then `Session.restore` per tab): attachments, also remote ones after a question, settings,
// variables, the database and schema in use, prepared statements.
//
// Bringing it back never holds the window up: it happens after the database is open, each
// attachment by itself (a file that is gone or locked does not stop the others), and what
// could not be brought back is a calm notice with a way out, not an error.
import DuckDBEngine
import Foundation

/// A database that was attached to a window's instance (`ATTACH '<path>' AS <name>`).
public struct PersistedAttachment: Codable, Equatable, Sendable {
    public var name: String
    public var path: String
    public var readOnly: Bool

    public init(name: String, path: String, readOnly: Bool) {
        self.name = name
        self.path = path
        self.readOnly = readOnly
    }

    public init(_ attachment: SessionState.Attachment) {
        self.init(name: attachment.name, path: attachment.path, readOnly: attachment.readOnly)
    }

    /// The attachments a catalog shows that can be made again: files with a path. (A database
    /// in memory that was attached has nothing to come back to; servers are not files.)
    public static func attachments(in snapshot: CatalogSnapshot) -> [PersistedAttachment] {
        snapshot.databases.compactMap { database in
            guard !database.isMain, let path = database.path, path.hasPrefix("/") else { return nil }
            return PersistedAttachment(name: database.name, path: path, readOnly: database.isReadOnly)
        }
    }
}

/// An attachment of the last session that could not be made again.
public struct AttachmentNotice: Equatable, Sendable, Identifiable {
    public enum Reason: Equatable, Sendable {
        case fileNotFound
        /// The engine's own words (the file is locked by another program, is not a database, ...).
        case failed(String)
    }
    public var attachment: PersistedAttachment
    public var reason: Reason
    public var id: String { attachment.name }

    public init(attachment: PersistedAttachment, reason: Reason) {
        self.attachment = attachment
        self.reason = reason
    }

    /// "Could not re-attach sales.duckdb: file not found"
    public var text: String {
        let file = (attachment.path as NSString).lastPathComponent
        switch reason {
        case .fileNotFound: return "Could not re-attach \(file): file not found"
        case .failed(let message): return "Could not re-attach \(file): " + (message.split(whereSeparator: \.isNewline).first.map(String.init) ?? message)
        }
    }
}

public enum SessionRestorePhase: Equatable, Sendable {
    /// Nothing to bring back, or all of it has been tried.
    case idle
    /// Attachments are being made again ("Restoring attached databases…").
    case restoring
}

extension SessionState {
    /// The instance's part alone: what `Instance.restore` puts back.
    var instancePart: SessionState {
        SessionState(version: version, extensions: extensions, extensionDirectory: extensionDirectory, attachments: attachments, globalSettings: globalSettings)
    }

    /// Whether `Session.restore` has anything to do with it.
    var hasSessionPart: Bool {
        !settings.isEmpty || currentDatabase != nil || searchPath != nil || !variables.isEmpty || !preparedStatements.isEmpty
    }
}

extension DatabaseWindowModel {
    /// The attachments the next launch brings back (files and remote ones alike).
    public var savedAttachments: [PersistedAttachment] { (instanceState?.attachments ?? []).map(PersistedAttachment.init) }

    /// The state of an earlier version's file (attachments from the catalog, a database and
    /// schema per tab) as the engine's.
    static func state(fromLegacy attachments: [PersistedAttachment]) -> SessionState? {
        attachments.isEmpty ? nil : SessionState(attachments: attachments.map { SessionState.Attachment(name: $0.name, path: $0.path, readOnly: $0.readOnly) })
    }

    /// Brings back what the last session had, once the database is open. Returns at once;
    /// `waitForRestore` waits (tests).
    func restoreSession(remote: RemoteRestore = .ask) {
        guard let instance, phase == .open else { return }
        var state = instanceState ?? SessionState()
        if !reattachesDatabases { state.attachments = [] }
        let sessions = tabs.compactMap { tab in tab.savedState.flatMap { $0.hasSessionPart ? (tab, $0) : nil } }
        guard !state.isEmpty || !sessions.isEmpty else {
            restorePhase = .idle
            capturesSessionState = true
            return
        }
        restorePhase = .restoring
        restoreNotices = []
        remoteConsentNeeded = []
        onRestoreChange?()
        let exists = fileExists
        // Each part as it happens: a database that is back shows in the sidebar, one that is
        // not is said at once.
        let events = instance.restoreEvents()
        let wanted = state.attachments
        let listening = Task { [weak self] in
            for await event in events {
                guard let self, self.instance === instance, case .item(let item) = event, item.kind == .attachment else { continue }
                if item.outcome == .restored { self.refreshCatalog() } else { self.note(item, of: wanted, exists: exists) }
            }
        }
        restoreTask = Task { [weak self] in
            let report = await instance.restore(state, remote: remote)
            listening.cancel()
            guard let self, self.instance === instance else { return }
            for item in report.items where item.kind == .attachment { self.note(item, of: wanted, exists: exists) }
            // Then each tab's own: settings, variables, the database and schema in use.
            for (tab, state) in sessions {
                guard self.instance === instance, let session = tab.session, !tab.isRunning else { continue }
                _ = await session.restore(state)
                tab.refreshCurrent()
                await tab.waitForCurrent()
            }
            guard self.instance === instance, !Task.isCancelled else { return }
            self.refreshCatalog()
            await self.waitForCatalog()
            self.restorePhase = .idle
            self.capturesSessionState = true
            self.captureSessionState()
            self.onRestoreChange?()
            self.onCatalogChange?()            // the editors look again: what failed for a missing database may work now
        }
    }

    /// What became of one attachment, as a notice (once per name) or as a question.
    private func note(_ item: RestoreItem, of wanted: [SessionState.Attachment], exists: (String) -> Bool) {
        guard let attachment = wanted.first(where: { $0.name == item.name }) else { return }
        switch item.outcome {
        case .restored:
            restoreNotices.removeAll { $0.id == item.name }
            remoteConsentNeeded.removeAll { $0 == item.name }
        case .failed(let message):
            guard !restoreNotices.contains(where: { $0.id == item.name }) else { return }
            let missing = !attachment.isRemote && attachment.path.hasPrefix("/") && !exists(attachment.path)
            restoreNotices.append(AttachmentNotice(attachment: PersistedAttachment(attachment), reason: missing ? .fileNotFound : .failed(message)))
        case .needsConsent:
            guard !remoteConsentNeeded.contains(item.name) else { return }
            remoteConsentNeeded.append(item.name)
        case .skipped, .cancelled:
            return
        }
        onRestoreChange?()
    }

    /// "Allow" on the line about remote databases of the last session: they are attached now
    /// (what is attached already is left alone), and the tabs that used them are in them again.
    public func allowRemoteRestore() {
        guard !remoteConsentNeeded.isEmpty, restorePhase == .idle else { return }
        capturesSessionState = false
        restoreSession(remote: .all)
    }

    /// "Not Now": the remote databases stay away for this session and are asked about next time.
    public func declineRemoteRestore() {
        guard !remoteConsentNeeded.isEmpty else { return }
        remoteConsentNeeded = []
        onRestoreChange?()
    }

    public func waitForRestore() async {
        await restoreTask?.value
        await waitForCapture()
    }

    /// Returns when no state is being asked for any more (one capture can follow another).
    func waitForCapture() async {
        while let task = captureTask { await task.value }
    }

    /// The sessions' states as they are now become what the next launch brings back: asked of
    /// every tab whose session says that something moved (`Session.stateRevision`), and of
    /// the tab in front for the instance's part (an attachment made through the sidebar moves
    /// no session). What could not be brought back this time stays in the list (the file may
    /// be there next time) until it is removed.
    func captureSessionState() {
        guard capturesSessionState, phase == .open, let instance else { return }
        guard captureTask == nil else { captureAgain = true; return }
        let due = tabs.filter { tab in tab.session != nil && !tab.isRunning && (tab === selectedTab || tab.session?.stateRevision != tab.capturedRevision) }
        guard !due.isEmpty else { return }
        captureTask = Task { [weak self] in
            var newest: SessionState?
            var changed = false
            for tab in due {
                guard let session = tab.session, let self, self.instance === instance else { break }
                let revision = session.stateRevision
                guard let state = try? await session.captureState() else { continue }
                guard self.instance === instance, tab.session === session else { break }
                tab.capturedRevision = revision
                newest = state
                // (The same for all tabs, and kept once for the window.)
                var own = state
                own.attachments = []; own.extensions = []; own.globalSettings = []; own.extensionDirectory = nil
                if tab.savedState != own { tab.savedState = own; changed = true }
            }
            guard let self else { return }
            self.captureTask = nil
            if self.instance === instance, self.capturesSessionState, var instancePart = newest?.instancePart {
                // What did not come back this time (a file that is gone, a remote database that
                // was not allowed, the setting off) is kept for the next: only what was attached
                // in this session and is not any more was detached by the user.
                // Beside a database that is open read-only DuckDB attaches every other read-only too. That is this
                // launch's doing: an attachment that was kept as writable stays that for the next.
                if self.options.readOnly, let kept = self.instanceState?.attachments {
                    for index in instancePart.attachments.indices where instancePart.attachments[index].readOnly {
                        let now = instancePart.attachments[index]
                        if kept.contains(where: { $0.name == now.name && $0.path == now.path && !$0.readOnly }) { instancePart.attachments[index].readOnly = false }
                    }
                }
                let live = Set(instancePart.attachments.map(\.name))
                self.attachedInThisSession.formUnion(live)
                let waiting = (self.instanceState?.attachments ?? []).filter { !live.contains($0.name) && !self.attachedInThisSession.contains($0.name) }
                instancePart.attachments += waiting
                if instancePart != self.instanceState { self.instanceState = instancePart.isEmpty ? nil : instancePart; changed = true }
            }
            if changed { self.saveNow() }
            if self.captureAgain {
                self.captureAgain = false
                self.captureSessionState()
            }
        }
    }

    /// "Remove" on a notice: the attachment is forgotten.
    public func removeNotice(_ notice: AttachmentNotice) {
        restoreNotices.removeAll { $0.id == notice.id }
        instanceState?.attachments.removeAll { $0.name == notice.attachment.name }
        saveNow()
        onRestoreChange?()
    }

    /// "Locate…" on a notice: the same database under its old name from another place.
    public func locate(_ notice: AttachmentNotice, at file: URL) async {
        guard let instance else { return }
        var attachment = notice.attachment
        attachment.path = file.path
        do {
            try await instance.catalog.attach(file, as: attachment.name, readOnly: attachment.readOnly)
            restoreNotices.removeAll { $0.id == notice.id }
            instanceState?.attachments.removeAll { $0.name == notice.attachment.name }
            refreshCatalog()
            await waitForCatalog()
            captureSessionState()
            await waitForCapture()
        } catch {
            let message = (error as? EngineError)?.description ?? error.localizedDescription
            if let index = restoreNotices.firstIndex(where: { $0.id == notice.id }) {
                restoreNotices[index] = AttachmentNotice(attachment: attachment, reason: .failed(message))
            }
        }
        onRestoreChange?()
    }
}
