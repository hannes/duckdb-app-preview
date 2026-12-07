// The preferences of a run that only draws or checks windows (`--render-shots`). Such a run
// must leave the account's preferences alone: macOS keeps them per account, whatever HOME and
// CFFIXED_USER_HOME say, so a run that forgets remembered window frames through
// `UserDefaults.standard` rewrote a file under the real ~/Library/Preferences every time.
//
// Here the preferences are a dictionary in the process, read from and written to one file in
// the run's scratch home (or kept in memory only, for a scene's own settings), and for the
// length of the run `UserDefaults.standard` IS that object: the app's code and AppKit (the
// frames of windows and split views it remembers by name) read and write it and nothing else.
import Foundation

final class ShotDefaults: UserDefaults {
    private let file: URL?
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private var registered: [String: Any] = [:]

    /// `file`: where the values are kept between the processes of one check (a property list);
    /// `nil` keeps them for the life of the object only.
    init(file: URL?) {
        self.file = file
        if let file, let read = NSDictionary(contentsOf: file) as? [String: Any] { values = read }
        // (The designated initializer; with no suite it would be the process's own domain,
        // of which nothing is used: every reading and writing method is overridden below.)
        super.init(suiteName: nil)!
    }

    /// From here on `UserDefaults.standard` is `defaults`, for everybody in the process.
    static func install(_ defaults: ShotDefaults) {
        guard let method = class_getClassMethod(UserDefaults.self, NSSelectorFromString("standardUserDefaults")) else {
            print("shots: the preferences cannot be kept apart from the account's; not run")
            exit(1)
        }
        let replacement: @convention(block) (AnyObject) -> UserDefaults = { _ in defaults }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        guard UserDefaults.standard === defaults else {
            print("shots: the preferences are still the account's; not run")
            exit(1)
        }
    }

    private func changed() {
        if let file {
            let copy = lock.withLock { values }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            (copy as NSDictionary).write(to: file, atomically: true)
        }
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }

    // MARK: reading

    override func object(forKey defaultName: String) -> Any? {
        lock.withLock { values[defaultName] ?? registered[defaultName] }
    }
    override func string(forKey defaultName: String) -> String? {
        let value = object(forKey: defaultName)
        return value as? String ?? (value as? NSNumber)?.stringValue
    }
    override func array(forKey defaultName: String) -> [Any]? { object(forKey: defaultName) as? [Any] }
    override func dictionary(forKey defaultName: String) -> [String: Any]? { object(forKey: defaultName) as? [String: Any] }
    override func data(forKey defaultName: String) -> Data? { object(forKey: defaultName) as? Data }
    override func stringArray(forKey defaultName: String) -> [String]? { object(forKey: defaultName) as? [String] }
    private func number(_ key: String) -> NSNumber? {
        let value = object(forKey: key)
        if let number = value as? NSNumber { return number }
        if let text = value as? String {
            if let double = Double(text) { return NSNumber(value: double) }
            if ["yes", "true"].contains(text.lowercased()) { return true }
        }
        return nil
    }
    override func integer(forKey defaultName: String) -> Int { number(defaultName)?.intValue ?? 0 }
    override func float(forKey defaultName: String) -> Float { number(defaultName)?.floatValue ?? 0 }
    override func double(forKey defaultName: String) -> Double { number(defaultName)?.doubleValue ?? 0 }
    override func bool(forKey defaultName: String) -> Bool { number(defaultName)?.boolValue ?? false }
    override func url(forKey defaultName: String) -> URL? {
        let value = object(forKey: defaultName)
        if let text = value as? String { return URL(fileURLWithPath: (text as NSString).expandingTildeInPath) }
        if let data = value as? Data { return try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSURL.self, from: data) as URL? }
        return nil
    }
    override func dictionaryRepresentation() -> [String: Any] {
        lock.withLock { registered.merging(values) { _, new in new } }
    }
    override func objectIsForced(forKey key: String) -> Bool { false }

    // MARK: writing

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock { values[defaultName] = value }
        changed()
    }
    override func set(_ value: Int, forKey defaultName: String) { set(NSNumber(value: value), forKey: defaultName) }
    override func set(_ value: Float, forKey defaultName: String) { set(NSNumber(value: value), forKey: defaultName) }
    override func set(_ value: Double, forKey defaultName: String) { set(NSNumber(value: value), forKey: defaultName) }
    override func set(_ value: Bool, forKey defaultName: String) { set(NSNumber(value: value), forKey: defaultName) }
    override func set(_ url: URL?, forKey defaultName: String) {
        set(url.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0 as NSURL, requiringSecureCoding: true) }, forKey: defaultName)
    }
    override func removeObject(forKey defaultName: String) {
        lock.withLock { values[defaultName] = nil }
        changed()
    }
    override func register(defaults registrationDictionary: [String: Any]) {
        lock.withLock { registered.merge(registrationDictionary) { _, new in new } }
    }
    @discardableResult
    override func synchronize() -> Bool { true }

    // MARK: domains (nothing of the account's is read or changed through this object)

    override func persistentDomain(forName domainName: String) -> [String: Any]? { nil }
    override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {}
    override func removePersistentDomain(forName domainName: String) {
        lock.withLock { values.removeAll() }
        changed()
    }
    override func addSuite(named suiteName: String) {}
    override func removeSuite(named suiteName: String) {}
}
