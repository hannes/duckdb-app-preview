// The SHA-256 that Linux uses in place of CryptoKit: the standard's examples, and, where
// CryptoKit is (the Mac), the same bytes as CryptoKit for many lengths and ways of feeding it.
import Foundation
import SHA256Fallback
import Testing
#if canImport(CryptoKit)
import CryptoKit
#endif

private func hex(_ digest: SHA256Fallback.SHA256Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

@Test func theStandardsExamples() {
    #expect(hex(SHA256Fallback.SHA256.hash(data: Data())) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    #expect(hex(SHA256Fallback.SHA256.hash(data: Data("abc".utf8))) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    #expect(hex(SHA256Fallback.SHA256.hash(data: Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)))
            == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    // A million times "a", in pieces that do not line up with the blocks.
    var hasher = SHA256Fallback.SHA256()
    let piece = Data(repeating: 0x61, count: 1_000)
    for _ in 0..<1_000 { hasher.update(data: piece) }
    #expect(hex(hasher.finalize()) == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
}

@Test func aDigestIsUsedAsTheCallersUseCryptoKits() {
    // ResultStore.swift and AskArchive.swift: the first bytes, as hexadecimal.
    let digest = SHA256Fallback.SHA256.hash(data: Data("abc".utf8))
    #expect(digest.prefix(5).map { String(format: "%02x", $0) }.joined() == "ba7816bf8f")
    #expect(Array(digest).count == 32)
}

#if canImport(CryptoKit)
@Test func theSameBytesAsCryptoKit() {
    var generator = SystemRandomNumberGenerator()
    for length in Array(0...200) + [255, 256, 257, 1_000, 4_095, 4_096, 4_097, 70_001] {
        let data = Data((0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) })
        let expected = CryptoKit.SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #expect(hex(SHA256Fallback.SHA256.hash(data: data)) == expected, "length \(length)")
        // The same in pieces of uneven sizes, and from a slice (whose indices do not begin at 0).
        var hasher = SHA256Fallback.SHA256()
        var rest = data[...]
        var size = 1
        while !rest.isEmpty {
            hasher.update(data: rest.prefix(size))
            rest = rest.dropFirst(size)
            size = size * 3 % 97 + 1
        }
        #expect(hex(hasher.finalize()) == expected, "length \(length), in pieces")
    }
}
#endif
