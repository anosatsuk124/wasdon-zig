// Generate `UdonFields.swift` with zero-cost `Fields.<name>` accessors from `wasdon.meta.json`.
// Usage: swift gen-fields.swift <wasdon.meta.json> <bindings/UdonTypes.swift> <out/UdonFields.swift>

import Foundation

guard CommandLine.arguments.count == 4 else {
    fputs("usage: gen-fields.swift <meta.json> <UdonTypes.swift> <output.swift>\n", stderr)
    exit(2)
}

let metaPath = CommandLine.arguments[1]
let typesPath = CommandLine.arguments[2]
let outPath = CommandLine.arguments[3]

let swiftKeywords: Set<String> = [
    "Any", "Protocol", "Self", "Type", "as", "associatedtype", "break", "case",
    "catch", "class", "continue", "default", "defer", "deinit", "do", "else",
    "enum", "extension", "fallthrough", "false", "fileprivate", "for", "func",
    "guard", "if", "import", "in", "infix", "init", "inout", "internal", "is",
    "let", "nil", "open", "operator", "postfix", "prefix", "private", "protocol",
    "public", "repeat", "rethrows", "return", "self", "static", "struct",
    "subscript", "super", "switch", "throw", "throws", "true", "try", "typealias",
    "var", "where", "while", "_",
]

struct FieldTypeMapping {
    let swiftType: String
    let rawType: String
    let fromRaw: (String) -> String
    let toRaw: (String) -> String
}

let knownFieldTypes: [String: FieldTypeMapping] = [
    "bool": FieldTypeMapping(swiftType: "Bool", rawType: "Int32", fromRaw: { "(\($0) != 0)" }, toRaw: { "(\($0) ? Int32(1) : Int32(0))" }),
    "SystemBoolean": FieldTypeMapping(swiftType: "Bool", rawType: "Int32", fromRaw: { "(\($0) != 0)" }, toRaw: { "(\($0) ? Int32(1) : Int32(0))" }),
    "int": FieldTypeMapping(swiftType: "Int32", rawType: "Int32", fromRaw: { $0 }, toRaw: { $0 }),
    "SystemInt32": FieldTypeMapping(swiftType: "Int32", rawType: "Int32", fromRaw: { $0 }, toRaw: { $0 }),
    "uint": FieldTypeMapping(swiftType: "UInt32", rawType: "Int32", fromRaw: { "UInt32(bitPattern: \($0))" }, toRaw: { "Int32(bitPattern: \($0))" }),
    "SystemUInt32": FieldTypeMapping(swiftType: "UInt32", rawType: "Int32", fromRaw: { "UInt32(bitPattern: \($0))" }, toRaw: { "Int32(bitPattern: \($0))" }),
    "float": FieldTypeMapping(swiftType: "Float", rawType: "Float", fromRaw: { $0 }, toRaw: { $0 }),
    "SystemSingle": FieldTypeMapping(swiftType: "Float", rawType: "Float", fromRaw: { $0 }, toRaw: { $0 }),
    "SystemInt64": FieldTypeMapping(swiftType: "Int64", rawType: "Int64", fromRaw: { $0 }, toRaw: { $0 }),
    "SystemUInt64": FieldTypeMapping(swiftType: "UInt64", rawType: "Int64", fromRaw: { "UInt64(bitPattern: \($0))" }, toRaw: { "Int64(bitPattern: \($0))" }),
    "SystemDouble": FieldTypeMapping(swiftType: "Double", rawType: "Double", fromRaw: { $0 }, toRaw: { $0 }),
    "string": FieldTypeMapping(swiftType: "SystemString", rawType: "Int32", fromRaw: { "SystemString(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" }),
    "SystemString": FieldTypeMapping(swiftType: "SystemString", rawType: "Int32", fromRaw: { "SystemString(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" }),
    "object": FieldTypeMapping(swiftType: "SystemObject", rawType: "Int32", fromRaw: { "SystemObject(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" }),
    "SystemObject": FieldTypeMapping(swiftType: "SystemObject", rawType: "Int32", fromRaw: { "SystemObject(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" }),
    "gameobject": FieldTypeMapping(swiftType: "GameObject", rawType: "Int32", fromRaw: { "GameObject(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" }),
    "UnityEngineGameObject": FieldTypeMapping(swiftType: "GameObject", rawType: "Int32", fromRaw: { "GameObject(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" }),
    "transform": FieldTypeMapping(swiftType: "Transform", rawType: "Int32", fromRaw: { "Transform(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" }),
    "UnityEngineTransform": FieldTypeMapping(swiftType: "Transform", rawType: "Int32", fromRaw: { "Transform(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" }),
    "udonBehaviour": FieldTypeMapping(swiftType: "UdonBehaviour", rawType: "Int32", fromRaw: { "UdonBehaviour(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" }),
    "VRCUdonUdonBehaviour": FieldTypeMapping(swiftType: "UdonBehaviour", rawType: "Int32", fromRaw: { "UdonBehaviour(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" }),
    "VRCUdonCommonInterfacesIUdonEventReceiver": FieldTypeMapping(swiftType: "UdonBehaviour", rawType: "Int32", fromRaw: { "UdonBehaviour(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" }),
    "SystemByteArray": FieldTypeMapping(swiftType: "ByteArray", rawType: "Int32", fromRaw: { "ByteArray(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" }),
    "VRCSDKBaseVRCPlayerApi": FieldTypeMapping(swiftType: "VRCPlayerApi", rawType: "Int32", fromRaw: { "VRCPlayerApi(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" }),
]

let stripPrefixes = [
    "VRCSDK3Components",
    "VRCSDKBase",
    "VRCSDK3",
    "UnityEngineUI",
    "UnityEngine",
    "TMPro",
    "System",
]

func sanitize(_ name: String) -> String {
    var out = ""
    for ch in name {
        if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_") {
            out.append(ch)
        } else {
            out.append("_")
        }
    }
    if out.isEmpty {
        return "_"
    }
    if let first = out.first, first.isNumber {
        return "_" + out
    }
    return out
}

func escapeIdent(_ name: String) -> String {
    swiftKeywords.contains(name) ? name + "_" : name
}

func loadHandleStructs(from path: String) -> Set<String> {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
        return []
    }
    var result: Set<String> = []
    for line in text.split(separator: "\n") {
        let s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("struct "), let colonRange = s.range(of: ": UdonHandle {") {
            let name = String(s[s.index(s.startIndex, offsetBy: 7)..<colonRange.lowerBound])
            result.insert(name)
        }
    }
    return result
}

func resolveFieldType(_ ftype: String, handleStructs: Set<String>) -> FieldTypeMapping {
    if let known = knownFieldTypes[ftype] {
        return known
    }
    if handleStructs.contains(ftype) {
        return FieldTypeMapping(swiftType: ftype, rawType: "Int32", fromRaw: { "\(ftype)(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" })
    }
    for pref in stripPrefixes {
        if ftype.hasPrefix(pref) && ftype.count > pref.count {
            let short = String(ftype.dropFirst(pref.count))
            if handleStructs.contains(short) {
                return FieldTypeMapping(swiftType: short, rawType: "Int32", fromRaw: { "\(short)(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" })
            }
        }
    }
    return FieldTypeMapping(swiftType: "SystemObject", rawType: "Int32", fromRaw: { "SystemObject(rawHandle: \($0))" }, toRaw: { "\($0).rawHandle" })
}

let data: Data
do {
    data = try Data(contentsOf: URL(fileURLWithPath: metaPath))
} catch {
    fputs("failed to read \(metaPath): \(error)\n", stderr)
    exit(1)
}

guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
    fputs("invalid JSON in \(metaPath)\n", stderr)
    exit(1)
}

let fields = (root["fields"] as? [String: Any]) ?? [:]
if fields.isEmpty {
    try? FileManager.default.removeItem(atPath: outPath)
    exit(0)
}

let handleStructs = loadHandleStructs(from: typesPath)
var externLines = [
    "// Generated from wasdon.meta.json by Wasdon Swift build.",
    "",
]
var propLines = ["enum Fields {"]

for key in fields.keys.sorted() {
    guard let spec = fields[key] as? [String: Any],
          let source = spec["source"] as? [String: Any],
          (source["kind"] as? String) == "import",
          let getterImport = source["name"] as? String else {
        continue
    }
    let module = (source["module"] as? String) ?? "wasdon.field"
    let setterImport = source["setter"] as? String
    let ftype = (spec["type"] as? String) ?? "object"
    let mapping = resolveFieldType(ftype, handleStructs: handleStructs)

    let safeKey = sanitize(key)
    let propName = escapeIdent(safeKey)
    let getFn = "_wasdon_field_get_\(safeKey)"

    externLines.append("@_extern(c)")
    externLines.append("@_extern(wasm, module: \"\(module)\", name: \"\(getterImport)\")")
    externLines.append("func \(getFn)() -> \(mapping.rawType)")

    let getBody = mapping.fromRaw("\(getFn)()")
    if let setter = setterImport {
        let setFn = "_wasdon_field_set_\(safeKey)"
        externLines.append("@_extern(c)")
        externLines.append("@_extern(wasm, module: \"\(module)\", name: \"\(setter)\")")
        externLines.append("func \(setFn)(_ value: \(mapping.rawType))")

        let setExpr = mapping.toRaw("newValue")
        propLines.append("    @inline(__always)")
        propLines.append("    static var \(propName): \(mapping.swiftType) {")
        propLines.append("        get { \(getBody) }")
        propLines.append("        set { \(setFn)(\(setExpr)) }")
        propLines.append("    }")
    } else {
        propLines.append("    @inline(__always)")
        propLines.append("    static var \(propName): \(mapping.swiftType) {")
        propLines.append("        \(getBody)")
        propLines.append("    }")
    }
}

propLines.append("}")
let output = (externLines + [""] + propLines).joined(separator: "\n") + "\n"

do {
    let outURL = URL(fileURLWithPath: outPath)
    try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try output.write(to: outURL, atomically: true, encoding: .utf8)
} catch {
    fputs("failed to write \(outPath): \(error)\n", stderr)
    exit(1)
}
