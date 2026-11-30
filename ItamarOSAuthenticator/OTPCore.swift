import Foundation
import CryptoKit

/// Public metadata for one authenticator account. The secret itself lives in the Keychain under `id`.
struct OTPEntry: Codable, Identifiable, Equatable {
    let id: UUID
    var issuer: String
    var label: String
    var method: String
    var algorithm: String
    var period: Int
    var counter: UInt64
    var digits: Int

    init(id: UUID = UUID(), issuer: String, label: String, method: String, algorithm: String, period: Int, counter: UInt64, digits: Int) {
        self.id = id
        self.issuer = issuer
        self.label = label
        self.method = method
        self.algorithm = algorithm
        self.period = period
        self.counter = counter
        self.digits = digits
    }

    // Accounts saved by v1.4 and earlier have no `digits` field; they were always six digits.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        issuer = try c.decode(String.self, forKey: .issuer)
        label = try c.decode(String.self, forKey: .label)
        method = try c.decode(String.self, forKey: .method)
        algorithm = try c.decode(String.self, forKey: .algorithm)
        period = try c.decode(Int.self, forKey: .period)
        counter = try c.decode(UInt64.self, forKey: .counter)
        digits = try c.decodeIfPresent(Int.self, forKey: .digits) ?? 6
    }

    var isCounterBased: Bool { method == "hotp" }
}

/// An account parsed from a QR code, link or manual entry, before it is stored.
struct OTPAccountDraft {
    var issuer: String
    var label: String
    var method: String      // "totp" or "hotp"
    var algorithm: String   // "SHA1", "SHA256" or "SHA512"
    var digits: Int
    var period: Int
    var counter: UInt64
    var secret: Data
}

enum VaultFailure: LocalizedError {
    case text(String)
    var errorDescription: String? {
        if case .text(let message) = self { return message }
        return "Unknown authenticator error."
    }
}

enum OTP {
    static let supportedDigits = 6...8
    static let supportedAlgorithms = ["SHA1", "SHA256", "SHA512"]

    // MARK: Base32 (RFC 4648)

    private static let base32Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)

    static func base32(_ input: String) -> Data? {
        var bits = 0, buffer = 0
        var bytes: [UInt8] = []
        var found = false
        for ch in input.uppercased().utf8 {
            if ch == 32 || ch == 45 || ch == 61 { continue } // space, dash, padding
            guard let index = base32Alphabet.firstIndex(of: ch) else { return nil }
            found = true
            buffer = (buffer << 5) | index
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((buffer >> bits) & 255))
                buffer &= (1 << bits) - 1
            }
        }
        return found && !bytes.isEmpty ? Data(bytes) : nil
    }

    static func base32Encode(_ data: Data) -> String {
        var output = ""
        var buffer = 0, bits = 0
        for byte in data {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                output.append(Character(UnicodeScalar(base32Alphabet[(buffer >> bits) & 31])))
            }
            buffer &= (1 << bits) - 1
        }
        if bits > 0 {
            output.append(Character(UnicodeScalar(base32Alphabet[(buffer << (5 - bits)) & 31])))
        }
        return output
    }

    // MARK: HOTP / TOTP (RFC 4226 / RFC 6238)

    static func generate(secret: Data, counter: UInt64, algorithm: String, digits: Int = 6) -> String {
        var moving = counter.bigEndian
        let input = withUnsafeBytes(of: &moving) { Data($0) }
        let key = SymmetricKey(data: secret)
        let mac: [UInt8]
        switch algorithm.uppercased() {
        case "SHA256":
            mac = Array(HMAC<SHA256>.authenticationCode(for: input, using: key))
        case "SHA512":
            mac = Array(HMAC<SHA512>.authenticationCode(for: input, using: key))
        default:
            mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: input, using: key))
        }
        let start = Int(mac[mac.count - 1] & 0x0f)
        let value = (UInt32(mac[start] & 0x7f) << 24)
            | (UInt32(mac[start + 1]) << 16)
            | (UInt32(mac[start + 2]) << 8)
            | UInt32(mac[start + 3])
        let length = min(max(digits, supportedDigits.lowerBound), supportedDigits.upperBound)
        var modulus: UInt32 = 1
        for _ in 0..<length { modulus *= 10 }
        let code = String(value % modulus)
        return String(repeating: "0", count: length - code.count) + code
    }

    /// Splits a code into two readable groups, like "123 456" or "1234 5678".
    static func grouped(_ code: String) -> String {
        guard code.count > 4 else { return code }
        let split = code.index(code.startIndex, offsetBy: code.count / 2)
        return String(code[..<split]) + " " + String(code[split...])
    }

    // MARK: otpauth:// links

    static func parseOTPAuth(_ value: String) throws -> OTPAccountDraft {
        guard let url = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "otpauth",
              let method = url.host?.lowercased(),
              method == "totp" || method == "hotp" else {
            throw VaultFailure.text("Scan a valid otpauth:// QR code.")
        }
        let fields = Dictionary((url.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") },
                                uniquingKeysWith: { _, new in new })
        guard let digits = Int(fields["digits"] ?? "6"), supportedDigits.contains(digits) else {
            throw VaultFailure.text("Only 6, 7 or 8 digit codes are supported.")
        }
        let period = Int(fields["period"] ?? "30") ?? 30
        guard (10...300).contains(period) else { throw VaultFailure.text("Invalid code period.") }
        let algorithm = (fields["algorithm"] ?? "SHA1").uppercased().replacingOccurrences(of: "-", with: "")
        guard supportedAlgorithms.contains(algorithm) else { throw VaultFailure.text("Unsupported verification algorithm.") }
        guard let encoded = fields["secret"], let secret = base32(encoded), secret.count >= 10 else {
            throw VaultFailure.text("Invalid or missing secret key.")
        }
        let path = String(url.percentEncodedPath.dropFirst()).removingPercentEncoding ?? String(url.path.dropFirst())
        let (pathIssuer, account) = splitName(path)
        let issuer = fields["issuer"].flatMap { $0.isEmpty ? nil : $0 } ?? pathIssuer ?? ""
        let counter = UInt64(fields["counter"] ?? "0") ?? 0
        return OTPAccountDraft(issuer: issuer, label: account, method: method, algorithm: algorithm,
                               digits: digits, period: period, counter: counter, secret: secret)
    }

    static func otpauthURL(for entry: OTPEntry, secret: Data) -> String {
        var c = URLComponents()
        c.scheme = "otpauth"
        c.host = entry.method
        c.path = "/" + (entry.issuer.isEmpty ? entry.label : entry.issuer + ":" + entry.label)
        var items = [URLQueryItem(name: "secret", value: base32Encode(secret))]
        if !entry.issuer.isEmpty { items.append(URLQueryItem(name: "issuer", value: entry.issuer)) }
        items.append(URLQueryItem(name: "algorithm", value: entry.algorithm))
        items.append(URLQueryItem(name: "digits", value: String(entry.digits)))
        if entry.isCounterBased {
            items.append(URLQueryItem(name: "counter", value: String(entry.counter)))
        } else {
            items.append(URLQueryItem(name: "period", value: String(entry.period)))
        }
        c.queryItems = items
        return c.string ?? ""
    }

    /// "Issuer:account" → ("Issuer", "account"); "account" → (nil, "account").
    static func splitName(_ name: String) -> (String?, String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if let colon = trimmed.firstIndex(of: ":") {
            let issuer = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
            let account = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            return (issuer.isEmpty ? nil : issuer, account)
        }
        return (nil, trimmed)
    }
}

/// Reads and writes the `otpauth-migration://offline?data=…` format that Google Authenticator
/// uses for its "Transfer accounts" QR codes (a base64 protobuf `MigrationPayload`).
enum GoogleMigration {
    struct Batch {
        var accounts: [OTPAccountDraft]
        var skipped: Int
    }

    static func isMigrationLink(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("otpauth-migration://")
    }

    static func parse(_ value: String) throws -> Batch {
        guard let url = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "otpauth-migration",
              let encoded = url.queryItems?.first(where: { $0.name == "data" })?.value,
              let data = decodeBase64(encoded) else {
            throw VaultFailure.text("This is not a valid Google Authenticator export code.")
        }
        var accounts: [OTPAccountDraft] = []
        var skipped = 0
        var reader = ProtoReader(data)
        while let key = try reader.nextKey() {
            let (field, wire) = key
            if field == 1 && wire == 2 {
                if let draft = try parseParameters(reader.readBytes()) { accounts.append(draft) } else { skipped += 1 }
            } else {
                try reader.skip(wire)
            }
        }
        guard !accounts.isEmpty || skipped > 0 else {
            throw VaultFailure.text("The export code does not contain any accounts.")
        }
        return Batch(accounts: accounts, skipped: skipped)
    }

    private static func parseParameters(_ data: Data) throws -> OTPAccountDraft? {
        var reader = ProtoReader(data)
        var secret = Data(), name = "", issuer = ""
        var algorithm: UInt64 = 1, digits: UInt64 = 1, type: UInt64 = 2, counter: UInt64 = 0
        while let key = try reader.nextKey() {
            switch key {
            case (1, 2): secret = try reader.readBytes()
            case (2, 2): name = String(decoding: try reader.readBytes(), as: UTF8.self)
            case (3, 2): issuer = String(decoding: try reader.readBytes(), as: UTF8.self)
            case (4, 0): algorithm = try reader.readVarint()
            case (5, 0): digits = try reader.readVarint()
            case (6, 0): type = try reader.readVarint()
            case (7, 0): counter = try reader.readVarint()
            default: try reader.skip(key.1)
            }
        }
        let algorithmName: String
        switch algorithm {
        case 0, 1: algorithmName = "SHA1"
        case 2: algorithmName = "SHA256"
        case 3: algorithmName = "SHA512"
        default: return nil // MD5 and unknown algorithms are not supported
        }
        guard !secret.isEmpty, type == 1 || type == 2 || type == 0 else { return nil }
        let (nameIssuer, account) = OTP.splitName(name)
        return OTPAccountDraft(issuer: issuer.isEmpty ? (nameIssuer ?? "") : issuer,
                               label: account,
                               method: type == 1 ? "hotp" : "totp",
                               algorithm: algorithmName,
                               digits: digits == 2 ? 8 : 6,
                               period: 30,
                               counter: counter,
                               secret: secret)
    }

    /// Builds one or more export links. Google Authenticator puts up to 10 accounts in each QR code.
    /// Accounts it cannot represent (7 digits or a period other than 30 seconds) are left out.
    static func exportLinks(_ accounts: [(OTPEntry, Data)], perCode: Int = 10) -> (links: [String], omitted: Int) {
        let compatible = accounts.filter { entry, _ in
            (entry.digits == 6 || entry.digits == 8) && (entry.isCounterBased || entry.period == 30)
        }
        let batches = stride(from: 0, to: compatible.count, by: perCode).map {
            Array(compatible[$0..<min($0 + perCode, compatible.count)])
        }
        let batchID = Int32.random(in: 1...Int32.max)
        let links = batches.enumerated().map { index, batch -> String in
            var payload = ProtoWriter()
            for (entry, secret) in batch {
                var p = ProtoWriter()
                p.bytes(1, secret)
                p.bytes(2, Data((entry.issuer.isEmpty ? entry.label : entry.issuer + ":" + entry.label).utf8))
                p.bytes(3, Data(entry.issuer.utf8))
                p.varint(4, algorithmCodes[entry.algorithm] ?? 1)
                p.varint(5, entry.digits == 8 ? 2 : 1)
                p.varint(6, entry.isCounterBased ? 1 : 2)
                if entry.isCounterBased { p.varint(7, entry.counter) }
                payload.bytes(1, p.data)
            }
            payload.varint(2, 1)
            payload.varint(3, UInt64(batches.count))
            payload.varint(4, UInt64(index))
            payload.varint(5, UInt64(batchID))
            var c = URLComponents()
            c.scheme = "otpauth-migration"
            c.host = "offline"
            c.percentEncodedQueryItems = [URLQueryItem(name: "data", value: percentEncode(payload.data.base64EncodedString()))]
            return c.string ?? ""
        }
        return (links, accounts.count - compatible.count)
    }

    private static let algorithmCodes: [String: UInt64] = ["SHA1": 1, "SHA256": 2, "SHA512": 3]

    private static func percentEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func decodeBase64(_ raw: String) -> Data? {
        var value = raw.replacingOccurrences(of: " ", with: "+")
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while value.count % 4 != 0 { value.append("=") }
        return Data(base64Encoded: value)
    }
}

// MARK: Minimal protobuf wire format

private struct ProtoReader {
    private let bytes: [UInt8]
    private var index = 0
    init(_ data: Data) { bytes = Array(data) }

    private static let malformed = VaultFailure.text("The export code is damaged. Try scanning it again.")

    mutating func nextKey() throws -> (Int, Int)? {
        guard index < bytes.count else { return nil }
        let key = try readVarint()
        return (Int(key >> 3), Int(key & 7))
    }

    mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard index < bytes.count, shift < 64 else { throw Self.malformed }
            let byte = bytes[index]
            index += 1
            result |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
    }

    mutating func readBytes() throws -> Data {
        let length = try readVarint()
        guard length <= UInt64(bytes.count - index) else { throw Self.malformed }
        let end = index + Int(length)
        defer { index = end }
        return Data(bytes[index..<end])
    }

    mutating func skip(_ wire: Int) throws {
        switch wire {
        case 0: _ = try readVarint()
        case 1: try advance(8)
        case 2: _ = try readBytes()
        case 5: try advance(4)
        default: throw Self.malformed
        }
    }

    private mutating func advance(_ count: Int) throws {
        guard index + count <= bytes.count else { throw Self.malformed }
        index += count
    }
}

private struct ProtoWriter {
    private(set) var data = Data()

    private mutating func raw(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8(v & 0x7f) | 0x80)
            v >>= 7
        }
        data.append(UInt8(v))
    }

    mutating func varint(_ field: Int, _ value: UInt64) {
        raw(UInt64(field << 3))
        raw(value)
    }

    mutating func bytes(_ field: Int, _ value: Data) {
        raw(UInt64(field << 3 | 2))
        raw(UInt64(value.count))
        data.append(value)
    }
}
