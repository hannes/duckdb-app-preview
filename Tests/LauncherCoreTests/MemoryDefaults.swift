// Preferences for a test: a dictionary in the process. A suite of its own
// (`UserDefaults(suiteName:)`) is a file under the account's Library/Preferences whatever the
// home directory in effect is, and `removePersistentDomain(forName:)` leaves that file there:
// every run of the tests added some. Nothing of the account's is read or written through this.
import Foundation

final class MemoryDefaults: UserDefaults {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private var registered: [String: Any] = [:]

    // (The designated initializer; with no suite it would be the process's own domain, of
    // which nothing is used: every reading and writing method is overridden below.)
    init() { super.init(suiteName: nil)! }

    /// What was set, without what was only registered: what a file of preferences would hold.
    var written: [String: Any] { lock.withLock { values } }

    private func changed() { NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self) }
    private func number(_ key: String) -> NSNumber? {
        let value = object(forKey: key)
        if let number = value as? NSNumber { return number }
        if let text = value as? String {
            if let double = Double(text) { return NSNumber(value: double) }
            if ["yes", "true"].contains(text.lowercased()) { return true }
        }
        return nil
    }

    override func object(forKey defaultName: String) -> Any? { lock.withLock { values[defaultName] ?? registered[defaultName] } }
    override func string(forKey defaultName: String) -> String? {
        let value = object(forKey: defaultName)
        return value as? String ?? (value as? NSNumber)?.stringValue
    }
    override func array(forKey defaultName: String) -> [Any]? { object(forKey: defaultName) as? [Any] }
    override func dictionary(forKey defaultName: String) -> [String: Any]? { object(forKey: defaultName) as? [String: Any] }
    override func data(forKey defaultName: String) -> Data? { object(forKey: defaultName) as? Data }
    override func stringArray(forKey defaultName: String) -> [String]? { object(forKey: defaultName) as? [String] }
    override func integer(forKey defaultName: String) -> Int { number(defaultName)?.intValue ?? 0 }
    override func float(forKey defaultName: String) -> Float { number(defaultName)?.floatValue ?? 0 }
    override func double(forKey defaultName: String) -> Double { number(defaultName)?.doubleValue ?? 0 }
    override func bool(forKey defaultName: String) -> Bool { number(defaultName)?.boolValue ?? false }
    override func dictionaryRepresentation() -> [String: Any] { lock.withLock { registered.merging(values) { _, new in new } } }
    override func objectIsForced(forKey key: String) -> Bool { false }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock { values[defaultName] = value }
        changed()
    }
    override func set(_ value: Int, forKey defaultName: String) { set(NSNumber(value: value), forKey: defaultName) }
    override func set(_ value: Float, forKey defaultName: String) { set(NSNumber(value: value), forKey: defaultName) }
    override func set(_ value: Double, forKey defaultName: String) { set(NSNumber(value: value), forKey: defaultName) }
    override func set(_ value: Bool, forKey defaultName: String) { set(NSNumber(value: value), forKey: defaultName) }
    override func removeObject(forKey defaultName: String) {
        lock.withLock { values[defaultName] = nil }
        changed()
    }
    override func register(defaults registrationDictionary: [String: Any]) {
        lock.withLock { registered.merge(registrationDictionary) { _, new in new } }
    }
    @discardableResult
    override func synchronize() -> Bool { true }

    override func persistentDomain(forName domainName: String) -> [String: Any]? { nil }
    override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {}
    override func removePersistentDomain(forName domainName: String) {}
    override func addSuite(named suiteName: String) {}
    override func removeSuite(named suiteName: String) {}
}
