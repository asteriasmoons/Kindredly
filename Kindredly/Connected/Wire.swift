import Foundation

/// JSON exactly as it travels between the app and the Kindredly API.
nonisolated enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case integer(Int)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .integer(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .integer(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    subscript(key: String) -> JSONValue? {
        if case let .object(fields) = self { return fields[key] }
        return nil
    }

    var text: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    /// Every identifier mentioned anywhere in the value.
    var identifiers: Set<UUID> {
        switch self {
        case let .string(value): return value.count == 36 ? Set([UUID(uuidString: value)].compactMap { $0 }) : []
        case let .array(values): return values.reduce(into: []) { $0.formUnion($1.identifiers) }
        case let .object(fields): return fields.values.reduce(into: []) { $0.formUnion($1.identifiers) }
        default: return []
        }
    }
}

extension JSONValue {
    static func id(_ value: UUID) -> JSONValue { .string(value.uuidString.lowercased()) }
    static func id(_ value: UUID?) -> JSONValue { value.map { .id($0) } ?? .null }
    static func ids(_ values: some Sequence<UUID>) -> JSONValue {
        .array(values.map { $0.uuidString.lowercased() }.sorted().map { .string($0) })
    }

    /// Converts app data through the same encoder the API uses, so dates and nested enums keep one format.
    static func encoding(_ value: some Encodable) throws -> JSONValue {
        try Wire.decoder.decode(JSONValue.self, from: Wire.encoder.encode(value))
    }
}

/// Encoders that preserve PostgreSQL's microseconds. Edit conflicts are detected by comparing exact timestamps.
enum Wire {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(Wire.string(from: date))
        }
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = Wire.date(from: text) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date")
            }
            return date
        }
        return decoder
    }()

    nonisolated static func string(from date: Date) -> String {
        let micros = Int((date.timeIntervalSince1970 * 1_000_000).rounded())
        let seconds = Int((Double(micros) / 1_000_000).rounded(.down))
        let fraction = micros - seconds * 1_000_000
        let days = Int((Double(seconds) / 86_400).rounded(.down))
        let clock = seconds - days * 86_400
        let (year, month, day) = civil(days)
        func pad(_ value: Int, _ width: Int) -> String {
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        return "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))T\(pad(clock / 3600, 2)):\(pad(clock / 60 % 60, 2)):\(pad(clock % 60, 2)).\(pad(fraction, 6))Z"
    }

    nonisolated static func date(from text: String) -> Date? {
        guard let match = text.wholeMatch(of: /(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d):(\d\d)(?:\.(\d{1,9}))?(Z|[+-]\d\d(?::?\d\d)?)/),
              let year = Int(match.1), let month = Int(match.2), let day = Int(match.3),
              let hour = Int(match.4), let minute = Int(match.5), let second = Int(match.6),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        var offset = 0
        if match.8 != "Z" {
            let digits = match.8.dropFirst().filter(\.isNumber)
            offset = (Int(digits.prefix(2)) ?? 0) * 3600 + (Int(digits.dropFirst(2)) ?? 0) * 60
            if match.8.hasPrefix("-") { offset = -offset }
        }
        let fraction = match.7.flatMap { Double("0." + $0) } ?? 0
        let seconds = dayNumber(year, month, day) * 86_400 + hour * 3600 + minute * 60 + second - offset
        return Date(timeIntervalSince1970: Double(seconds) + fraction)
    }

    // Gregorian day arithmetic, independent of the device's calendar, locale, and time zone.
    private nonisolated static func dayNumber(_ year: Int, _ month: Int, _ day: Int) -> Int {
        let shifted = month <= 2 ? year - 1 : year
        let era = (shifted >= 0 ? shifted : shifted - 399) / 400
        let yearOfEra = shifted - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        return era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
    }

    private nonisolated static func civil(_ days: Int) -> (Int, Int, Int) {
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let index = (5 * dayOfYear + 2) / 153
        let month = index < 10 ? index + 3 : index - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, dayOfYear - (153 * index + 2) / 5 + 1)
    }
}

/// One change the server can validate and apply.
struct RemoteOperation: Codable, Equatable {
    let op: String
    var data: JSONValue

    init(_ op: String, _ data: [String: JSONValue]) {
        self.op = op
        self.data = .object(data)
    }

    /// Autosaved text can be replaced by a newer save before it is sent.
    var draftKey: String? { op == "draft.put" || op == "draft.delete" ? data["key"]?.text : nil }
    /// The part before the period, such as `post` or `edge`.
    var family: String { String(op.prefix(while: { $0 != "." })) }
}

/// A group of changes that succeeds or fails together. Its identifier makes retries safe.
struct PendingMutation: Codable, Identifiable, Equatable {
    var id = UUID()
    var createdAt = Date()
    var operations: [RemoteOperation]
    var attempts = 0

    var isDraft: Bool { operations.allSatisfy { $0.draftKey != nil } }
}

/// A change the server refused. Its content stays on the device until the person retries or discards it.
struct RejectedChange: Codable, Identifiable {
    var id: UUID { mutation.id }
    var mutation: PendingMutation
    var reason: String
    var date = Date()

    var title: String {
        switch mutation.operations.first?.op {
        case "post.put": return "Post"
        case "message.put": return "Message"
        case "comment.put": return "Reply"
        case "draft.put": return "Draft"
        case "profile.save", "profile.sections": return "Profile change"
        case let name? where name.hasPrefix("community."): return "Community change"
        default: return "Change"
        }
    }

    /// Text the person wrote, shown so nothing they typed disappears silently.
    var content: String? {
        for operation in mutation.operations {
            if let text = operation.data["text"]?.text { return text }
            for source in [operation.data, operation.data["value"] ?? .null] {
                guard let value = source["document"], let data = try? Wire.encoder.encode(value),
                      let document = try? Wire.decoder.decode(BlockDocument.self, from: data), document.hasContent else { continue }
                return document.plainText
            }
        }
        return nil
    }
}

/// Unsent work stored beside the account's cached workspace.
struct Outbox: Codable {
    var pending: [PendingMutation] = []
    var rejected: [RejectedChange] = []
    var uploads: [BlockMedia] = []
}
