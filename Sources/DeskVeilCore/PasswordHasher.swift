import CryptoKit
import Foundation

public struct PasswordHashRecord: Codable, Equatable, Sendable {
    public let saltHex: String
    public let hashHex: String

    public init(saltHex: String, hashHex: String) {
        self.saltHex = saltHex
        self.hashHex = hashHex
    }
}

public enum PasswordHasher {
    public static func makeRecord(password: String) -> PasswordHashRecord {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<bytes.count {
            bytes[i] = UInt8.random(in: 0...255)
        }
        let saltHex = bytes.map { String(format: "%02x", $0) }.joined()
        let hashHex = digest(password: password, saltHex: saltHex)
        return PasswordHashRecord(saltHex: saltHex, hashHex: hashHex)
    }

    public static func verify(password: String, against record: PasswordHashRecord) -> Bool {
        let candidate = digest(password: password, saltHex: record.saltHex)
        return constantTimeEqual(candidate, record.hashHex)
    }

    private static func digest(password: String, saltHex: String) -> String {
        let input = Data((saltHex + ":" + password).utf8)
        let hash = SHA256.hash(data: input)
        return hash.map { String(format: "%02x", $0) }.joined()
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
