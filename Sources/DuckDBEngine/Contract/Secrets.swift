// Secrets: the credentials DuckDB uses for remote files. Listed without their content,
// created from a typed description, dropped. What a secret holds goes from the caller to
// DuckDB and nowhere else.
import Foundation

/// A secret as DuckDB lists it. Never its content: DuckDB hands that out redacted, and the
/// engine does not pass even that on.
public struct SecretInfo: Sendable, Equatable {
    public var name: String
    /// "s3", "r2", "gcs", "http", "huggingface", "azure", ...
    public var type: String
    /// How it gets its values: "config" for values that were given, "credential_chain", ...
    public var provider: String
    /// Kept by DuckDB in its own secret storage on disk (and there again after a restart), or
    /// only for as long as the instance lives.
    public var isPersistent: Bool
    /// DuckDB's word for where it is kept: "memory", "local_file".
    public var storage: String
    /// The paths it is used for: `["s3://bucket/prefix"]`; the type's own default when none was given.
    public var scope: [String]
    public init(name: String, type: String, provider: String, isPersistent: Bool, storage: String, scope: [String]) {
        self.name = name; self.type = type; self.provider = provider; self.isPersistent = isPersistent; self.storage = storage; self.scope = scope
    }
}

/// A kind of secret this instance can make right now. Which there are depends on the
/// extensions that are loaded: http always; s3, r2, gcs, aws and huggingface with httpfs
/// (which the app has built in); azure only once the azure extension is installed and loaded
/// (`Instance.extensions`), after which it is listed here.
public struct SecretTypeInfo: Sendable, Equatable {
    public var type: String
    public var defaultProvider: String
    /// The extension the type comes from; empty for DuckDB's own.
    public var extensionName: String
    public init(type: String, defaultProvider: String, extensionName: String) { self.type = type; self.defaultProvider = defaultProvider; self.extensionName = extensionName }
}

/// What to make a secret of. Holds credentials: it is not Codable, prints nothing of them
/// (`description`, `dump`), and should live no longer than the call it is made for.
public struct SecretSpec: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public enum Kind: Sendable {
        /// Amazon S3 and what speaks its protocol. `endpoint` for another host; `urlStyle` "path" or "vhost".
        case s3(keyID: String, secret: String, region: String? = nil, endpoint: String? = nil, sessionToken: String? = nil, urlStyle: String? = nil, useSSL: Bool? = nil)
        /// Cloudflare R2.
        case r2(accountID: String, keyID: String, secret: String)
        /// Google Cloud Storage, with HMAC keys.
        case gcs(keyID: String, secret: String)
        /// Azure Blob Storage (needs the azure extension).
        case azure(connectionString: String)
        /// For plain HTTP(S): a bearer token, and headers to send with every request.
        case http(bearerToken: String? = nil, extraHeaders: [String: String] = [:])
        case huggingFace(token: String)
        /// Any other type DuckDB or an extension knows, with its options by DuckDB's names
        /// ("ACCOUNT_NAME", "PROVIDER", ...). Every value is treated as secret.
        case other(type: String, options: [String: String])
    }
    public var name: String
    public var kind: Kind
    /// Kept in DuckDB's secret storage on disk and there again after a restart; else it is
    /// gone with the instance.
    public var persistent: Bool
    /// The path the secret is for (`s3://bucket/prefix`); `nil` for every path of its type.
    public var scope: String?
    /// Take the place of a secret of the same name instead of failing.
    public var replaceExisting: Bool

    public init(name: String, kind: Kind, persistent: Bool = false, scope: String? = nil, replaceExisting: Bool = false) {
        self.name = name; self.kind = kind; self.persistent = persistent; self.scope = scope; self.replaceExisting = replaceExisting
    }

    /// DuckDB's name of the type.
    public var type: String {
        switch kind {
        case .s3: return "s3"
        case .r2: return "r2"
        case .gcs: return "gcs"
        case .azure: return "azure"
        case .http: return "http"
        case .huggingFace: return "huggingface"
        case .other(let type, _): return type
        }
    }
    /// The options as DuckDB names them, with their values, in a fixed order.
    var options: [(name: String, value: String)] {
        func some(_ pairs: [(String, String?)]) -> [(name: String, value: String)] { pairs.compactMap { pair in pair.1.map { (pair.0, $0) } } }
        switch kind {
        case .s3(let keyID, let secret, let region, let endpoint, let sessionToken, let urlStyle, let useSSL):
            return some([("KEY_ID", keyID), ("SECRET", secret), ("REGION", region), ("ENDPOINT", endpoint), ("SESSION_TOKEN", sessionToken), ("URL_STYLE", urlStyle),
                         ("USE_SSL", useSSL.map { $0 ? "true" : "false" })])
        case .r2(let accountID, let keyID, let secret): return [("ACCOUNT_ID", accountID), ("KEY_ID", keyID), ("SECRET", secret)]
        case .gcs(let keyID, let secret): return [("KEY_ID", keyID), ("SECRET", secret)]
        case .azure(let connectionString): return [("CONNECTION_STRING", connectionString)]
        case .http(let bearerToken, _): return some([("BEARER_TOKEN", bearerToken)])
        case .huggingFace(let token): return [("TOKEN", token)]
        case .other(_, let options): return options.keys.sorted().map { ($0, options[$0] ?? "") }
        }
    }
    var headers: [(name: String, value: String)] {
        if case .http(_, let extraHeaders) = kind { return extraHeaders.keys.sorted().map { ($0, extraHeaders[$0] ?? "") } }
        return []
    }
    /// Every text in the spec that must not be seen anywhere.
    var values: [String] { options.map(\.value) + headers.map(\.value) }

    public var description: String { "SecretSpec(\(name): \(type)\(persistent ? ", persistent" : "")\(scope.map { ", scope \($0)" } ?? ""), values withheld)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["name": name, "type": type, "persistent": persistent], displayStyle: .struct) }
}
