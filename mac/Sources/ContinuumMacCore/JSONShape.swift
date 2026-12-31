import Foundation

// The structure of a JSON document with every value removed: field names and kinds only, so it can be shared to
// settle a tool's format without any device's name, identifier or state. A field name that looks like an
// identifier (a dictionary keyed by one) is replaced by "<key>". Elements of an array are merged into one shape.
public indirect enum JSONShape: Equatable, Sendable {
    case null, bool, number, string
    case mixed
    case array(count: Int, element: JSONShape?)
    case object([String: JSONShape])
    case tooDeep

    public static let deepest = 32

    public init?(json data: Data) {
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        self = JSONShape.of(value, depth: 0)
    }

    static func of(_ value: Any, depth: Int) -> JSONShape {
        guard depth < deepest else { return .tooDeep }
        switch value {
        case is NSNull:
            return .null
        case let n as NSNumber:
            return CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool : .number
        case is String:
            return .string
        case let a as [Any]:
            let merged = a.reduce(nil as JSONShape?) { sofar, next in
                let shape = of(next, depth: depth + 1)
                return sofar.map { $0.merged(with: shape) } ?? shape
            }
            return .array(count: a.count, element: merged)
        case let d as [String: Any]:
            var fields: [String: JSONShape] = [:]
            for (k, v) in d {
                let name = looksLikeIdentifier(k) ? "<key>" : k
                let shape = of(v, depth: depth + 1)
                fields[name] = fields[name].map { $0.merged(with: shape) } ?? shape
            }
            return .object(fields)
        default:
            return .mixed
        }
    }

    func merged(with other: JSONShape) -> JSONShape {
        switch (self, other) {
        case _ where self == other:
            return self
        case let (.object(a), .object(b)):
            return .object(a.merging(b) { $0.merged(with: $1) })
        case let (.array(n, a), .array(m, b)):
            let element: JSONShape? = switch (a, b) {
            case let (x?, y?): x.merged(with: y)
            default: a ?? b
            }
            return .array(count: max(n, m), element: element)
        default:
            return .mixed
        }
    }

    // UUIDs, long hex strings and other long runs without letters beyond a-f: identifiers, not field names.
    static func looksLikeIdentifier(_ key: String) -> Bool {
        let hex = key.unicodeScalars.filter { CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains($0) }.count
        let other = key.unicodeScalars.filter { !CharacterSet(charactersIn: "0123456789abcdefABCDEF-:").contains($0) }.count
        return key.count >= 12 && other == 0 && hex >= 12
    }

    // One line per field, as "path: kind"; arrays as "[n]". Sorted, so two runs compare line by line.
    public var lines: [String] {
        var out: [String] = []
        describe(into: &out, path: "")
        return out
    }

    private func describe(into out: inout [String], path: String) {
        let here = path.isEmpty ? "." : path
        switch self {
        case .null: out.append("\(here): null")
        case .bool: out.append("\(here): bool")
        case .number: out.append("\(here): number")
        case .string: out.append("\(here): string")
        case .mixed: out.append("\(here): mixed")
        case .tooDeep: out.append("\(here): too deep")
        case let .array(count, element):
            out.append("\(here): array [\(count)]")
            element?.describe(into: &out, path: path + "[]")
        case let .object(fields):
            out.append("\(here): object")
            for key in fields.keys.sorted() {
                fields[key]!.describe(into: &out, path: path + "." + key)
            }
        }
    }
}
