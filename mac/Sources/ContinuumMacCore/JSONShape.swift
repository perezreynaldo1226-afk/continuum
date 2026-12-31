import Foundation

// The structure of a JSON document with every value removed: field names and kinds only, to settle a tool's format
// without any device's name, identifier or state. A key is kept only if it reads as a schema field (camelCase ASCII
// letters, at most two digits at the end, 40 characters or fewer); any other key, such as a device's name, an email,
// a host name or an identifier keying a dictionary, becomes "<key>". That can't rule out a dynamic key that happens to
// look like a field, so a report is still shown to the owner before it is copied, and treated as possibly sensitive.
// Elements of an array are merged into one shape.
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
                let name = isFieldName(k) ? k : "<key>"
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

    // A field name as a schema writes it: lowercase ASCII letter first, then letters, then at most two digits.
    static func isFieldName(_ key: String) -> Bool {
        guard key.count <= 40, key.unicodeScalars.allSatisfy(\.isASCII), let first = key.first, first.isLowercase,
              first.isLetter else { return false }
        let digits = key.reversed().prefix { $0.isNumber }.count
        let letters = key.dropLast(digits)
        return digits <= 2 && letters.allSatisfy { $0.isLetter }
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
