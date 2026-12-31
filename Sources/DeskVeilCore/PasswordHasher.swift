import CommonCrypto
import CryptoKit
import Foundation
import Security

public struct PasswordHashRecord: Codable, Equatable, Sendable {
    public let saltHex: String
    public let hashHex: String
    /// PBKDF2-HMAC-SHA256 iteration count. `nil` indicates a legacy single-round SHA-256 record
    /// so previously saved passwords remain verifiable without forcing a reset.
    public let iterations: Int?

    public init(saltHex: String, hashHex: String, iterations: Int? = nil) {
        self.saltHex = saltHex
        self.hashHex = hashHex
        self.iterations = iterations
    }
}

public enum PasswordHasher {
    public static let defaultIterations = 100_000
    private static let keyLength = 32

    public static func makeRecord(password: String) -> PasswordHashRecord {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        let saltHex = bytes.map { String(format: "%02x", $0) }.joined()
        let hashHex = pbkdf2Digest(password: password, saltBytes: bytes, iterations: defaultIterations)
            ?? legacyDigest(password: password, saltHex: saltHex)
        let iterations: Int? = pbkdf2Digest(password: password, saltBytes: bytes, iterations: defaultIterations) != nil
            ? defaultIterations
            : nil
        return PasswordHashRecord(saltHex: saltHex, hashHex: hashHex, iterations: iterations)
    }

    public static func verify(password: String, against record: PasswordHashRecord) -> Bool {
        let candidate: String
        if let iterations = record.iterations, iterations > 0,
           let saltBytes = bytesFromHex(record.saltHex),
           let derived = pbkdf2Digest(password: password, saltBytes: saltBytes, iterations: iterations) {
            candidate = derived
        } else {
            candidate = legacyDigest(password: password, saltHex: record.saltHex)
        }
        return constantTimeEqual(candidate, record.hashHex)
    }

    private static func pbkdf2Digest(password: String, saltBytes: [UInt8], iterations: Int) -> String? {
        let passwordData = Array(password.utf8)
        var derived = [UInt8](repeating: 0, count: keyLength)
        let result = derived.withUnsafeMutableBytes { derivedBuf in
            saltBytes.withUnsafeBytes { saltBuf in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passwordData.map { CChar(bitPattern: $0) },
                    passwordData.count,
                    saltBuf.bindMemory(to: UInt8.self).baseAddress,
                    saltBytes.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    UInt32(iterations),
                    derivedBuf.bindMemory(to: UInt8.self).baseAddress,
                    keyLength
                )
            }
        }
        guard result == kCCSuccess else { return nil }
        return derived.map { String(format: "%02x", $0) }.joined()
    }

    private static func legacyDigest(password: String, saltHex: String) -> String {
        let input = Data((saltHex + ":" + password).utf8)
        let hash = SHA256.hash(data: input)
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    private static func bytesFromHex(_ hex: String) -> [UInt8]? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        return bytes
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}
