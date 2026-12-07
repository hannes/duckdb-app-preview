// Verifies an update archive's EdDSA signature against the public key the app ships with
// (SUPublicEDKey). This is the check Sparkle performs on the user's Mac, so a release whose
// signing key does not match the installed apps fails here instead of in the field.
//
//   swift verify-ed-signature.swift <archive> <base64 signature> <base64 public key>
import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 4 else {
    FileHandle.standardError.write("usage: verify-ed-signature.swift <archive> <signature> <public key>\n".data(using: .utf8)!)
    exit(2)
}
guard let data = FileManager.default.contents(atPath: args[1]),
      let signature = Data(base64Encoded: args[2]), signature.count == 64,
      let keyData = Data(base64Encoded: args[3]), keyData.count == 32,
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else {
    FileHandle.standardError.write("error: unreadable archive, signature or public key\n".data(using: .utf8)!)
    exit(2)
}
if key.isValidSignature(signature, for: data) {
    print("EdDSA signature matches SUPublicEDKey")
} else {
    FileHandle.standardError.write("error: EdDSA signature does NOT match SUPublicEDKey\n".data(using: .utf8)!)
    exit(1)
}
