import Foundation

/// A JSON object read leniently: printer firmware is loose about types (numbers as text, flags as numbers).
struct JSONObject {
    let raw: [String: Any]

    init(_ raw: [String: Any]) { self.raw = raw }

    init?(data: Data) {
        guard let value = try? JSONSerialization.jsonObject(with: data), let object = value as? [String: Any] else { return nil }
        raw = object
    }

    init?(text: String) {
        self.init(data: Data(text.utf8))
    }

    func has(_ key: String) -> Bool { raw[key] != nil && !(raw[key] is NSNull) }

    /// Text as it is, or a number written out.
    func string(_ key: String) -> String {
        switch raw[key] {
        case let text as String: return text
        case let number as NSNumber: return number.stringValue
        default: return ""
        }
    }

    func number(_ key: String) -> Double? {
        switch raw[key] {
        case let number as NSNumber: return number.doubleValue
        case let text as String: return Double(text.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    func int(_ key: String, _ fallback: Int = 0) -> Int {
        guard let value = number(key), value.isFinite else { return fallback }
        return Int(max(min(value, 9e15), -9e15))
    }

    func flag(_ key: String, _ fallback: Bool = false) -> Bool {
        switch raw[key] {
        case let number as NSNumber: return number.doubleValue != 0
        case let text as String: return text == "true" || text == "1"
        default: return fallback
        }
    }

    func object(_ key: String) -> JSONObject? {
        (raw[key] as? [String: Any]).map(JSONObject.init)
    }

    func array(_ key: String) -> [Any] {
        raw[key] as? [Any] ?? []
    }

    func strings(_ key: String) -> [String] {
        array(key).compactMap { $0 as? String }
    }

    /// The object written out again (for handing an inner object on as text).
    var text: String {
        guard let data = try? JSONSerialization.data(withJSONObject: raw), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}

/// A string as a JSON string literal, quotes included.
func jsonQuoted(_ text: String) -> String {
    var out = "\""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default:
            if scalar.value < 0x20 {
                out += String(format: "\\u%04x", scalar.value)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
    }
    return out + "\""
}
