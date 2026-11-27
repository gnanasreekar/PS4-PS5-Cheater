import Foundation

enum ScanExecutionMode: String, CaseIterable, Identifiable {
    case auto = "Auto (Turbo)"
    case network = "Network (3x)"
    case console = "Console (Legacy)"

    var id: String { rawValue }
}

enum ScanValueType: UInt8, CaseIterable, Identifiable, Codable {
    case uint8 = 0
    case int8 = 1
    case uint16 = 2
    case int16 = 3
    case uint32 = 4
    case int32 = 5
    case uint64 = 6
    case int64 = 7
    case float = 8
    case double = 9
    case byteArray = 10
    case string = 11

    var id: UInt8 { rawValue }

    var displayName: String {
        switch self {
        case .uint8: return "1 Byte (UInt8)"
        case .int8: return "1 Byte (Int8)"
        case .uint16: return "2 Bytes (UInt16)"
        case .int16: return "2 Bytes (Int16)"
        case .uint32: return "4 Bytes (UInt32)"
        case .int32: return "4 Bytes (Int32)"
        case .uint64: return "8 Bytes (UInt64)"
        case .int64: return "8 Bytes (Int64)"
        case .float: return "Float"
        case .double: return "Double"
        case .byteArray: return "Array of Bytes (Hex)"
        case .string: return "String (ASCII)"
        }
    }

    var shortName: String {
        switch self {
        case .uint8: return "1 Byte"
        case .int8: return "1 Byte (S)"
        case .uint16: return "2 Bytes"
        case .int16: return "2 Bytes (S)"
        case .uint32: return "4 Bytes"
        case .int32: return "4 Bytes (S)"
        case .uint64: return "8 Bytes"
        case .int64: return "8 Bytes (S)"
        case .float: return "Float"
        case .double: return "Double"
        case .byteArray: return "Hex"
        case .string: return "String"
        }
    }

    var byteSize: Int {
        switch self {
        case .uint8, .int8: return 1
        case .uint16, .int16: return 2
        case .uint32, .int32, .float: return 4
        case .uint64, .int64, .double: return 8
        case .byteArray, .string: return 0
        }
    }

    var defaultAlignment: Int {
        switch self {
        case .uint8, .int8, .byteArray, .string: return 1
        case .uint16, .int16: return 2
        case .uint32, .int32, .float: return 4
        case .uint64, .int64, .double: return 4
        }
    }

    var isInteger: Bool {
        switch self {
        case .uint8, .int8, .uint16, .int16, .uint32, .int32, .uint64, .int64:
            return true
        default:
            return false
        }
    }
}

enum ScanCompareType: UInt8, CaseIterable, Identifiable {
    case exactValue = 0
    case fuzzyValue = 1
    case biggerThan = 2
    case smallerThan = 3
    case valueBetween = 4
    case increasedValue = 5
    case increasedValueBy = 6
    case decreasedValue = 7
    case decreasedValueBy = 8
    case changedValue = 9
    case unchangedValue = 10
    case unknownInitialValue = 11

    var id: UInt8 { rawValue }

    var displayName: String {
        switch self {
        case .exactValue: return "Exact Value"
        case .fuzzyValue: return "Fuzzy Value"
        case .biggerThan: return "Bigger Than"
        case .smallerThan: return "Smaller Than"
        case .valueBetween: return "Value Between"
        case .increasedValue: return "Increased Value"
        case .increasedValueBy: return "Increased Value By"
        case .decreasedValue: return "Decreased Value"
        case .decreasedValueBy: return "Decreased Value By"
        case .changedValue: return "Changed Value"
        case .unchangedValue: return "Unchanged Value"
        case .unknownInitialValue: return "Unknown Initial Value"
        }
    }

    static var firstScanCases: [ScanCompareType] {
        [.exactValue, .biggerThan, .smallerThan, .valueBetween, .unknownInitialValue]
    }

    static var nextScanCases: [ScanCompareType] {
        [
            .exactValue,
            .increasedValue,
            .increasedValueBy,
            .decreasedValue,
            .decreasedValueBy,
            .changedValue,
            .unchangedValue,
            .biggerThan,
            .smallerThan,
            .valueBetween
        ]
    }

    var needsPrimaryValue: Bool {
        switch self {
        case .increasedValue, .decreasedValue, .changedValue, .unchangedValue, .unknownInitialValue:
            return false
        default:
            return true
        }
    }

    var needsSecondaryValue: Bool {
        self == .valueBetween
    }
}

struct ProcessItem: Identifiable, Hashable {
    let pid: Int32
    let name: String
    var id: Int32 { pid }
    var displayName: String { "[\(pid)] \(name)" }
}

struct ProcessInfoModel {
    let pid: Int32
    let name: String
    let path: String
    let titleID: String
    let contentID: String
}

struct MemorySection: Identifiable, Hashable {
    let index: Int
    let name: String
    let start: UInt64
    let end: UInt64
    let offset: UInt64
    let prot: UInt32
    var isSelected: Bool

    var id: Int { index }
    var length: UInt64 { end >= start ? end - start : 0 }

    var protString: String {
        var s = ""
        s += (prot & 0x01) != 0 ? "R" : "-"
        s += (prot & 0x02) != 0 ? "W" : "-"
        s += (prot & 0x04) != 0 ? "X" : "-"
        return s
    }

    var isReadable: Bool { (prot & 0x01) != 0 }
    var isWritable: Bool { (prot & 0x02) != 0 }
    var isExecutable: Bool { (prot & 0x04) != 0 }

    var startHex: String { String(format: "%016llX", start) }
    var endHex: String { String(format: "%016llX", end) }
    var sizeFormatted: String {
        ByteCountFormatter.string(fromByteCount: Int64(length), countStyle: .memory)
    }
}

struct ScanResult: Identifiable, Hashable {
    let address: UInt64
    let sectionIndex: Int
    let sectionName: String
    var valueBytes: Data
    var previousBytes: Data
    let valueType: ScanValueType
    var isHex: Bool

    var id: UInt64 { address }
    var addressHex: String { String(format: "%016llX", address) }

    var formattedValue: String {
        ValueCodec.format(bytes: valueBytes, type: valueType, isHex: isHex)
    }

    var formattedPreviousValue: String {
        ValueCodec.format(bytes: previousBytes, type: valueType, isHex: isHex)
    }
}

struct CheatEntry: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var isLocked: Bool = false
    var description: String
    var address: UInt64
    var sectionName: String = ""
    var valueType: ScanValueType
    var valueString: String
    var isHex: Bool = false
    var group: String = ""
    var pointerOffsets: [Int64] = []

    var isPointer: Bool { !pointerOffsets.isEmpty }

    var addressDisplay: String {
        if pointerOffsets.isEmpty {
            return String(format: "%016llX", address)
        } else {
            let offs = pointerOffsets.map { off in
                off >= 0 ? String(format: "+0x%llX", off) : String(format: "-0x%llX", -off)
            }.joined(separator: " -> ")
            return String(format: "[%016llX] %@", address, offs)
        }
    }
}

struct PointerChain: Identifiable, Hashable {
    let id = UUID()
    let baseAddress: UInt64
    let baseSectionName: String
    let offsets: [Int64]
    let resolvedAddress: UInt64

    var displayChain: String {
        let baseStr = String(format: "%016llX", baseAddress)
        let offStr = offsets.map { off in
            off >= 0 ? String(format: "+0x%llX", off) : String(format: "-0x%llX", -off)
        }.joined(separator: " -> ")
        return "\(baseSectionName.isEmpty ? "base" : baseSectionName): \(baseStr) \(offStr)"
    }
}

enum ValueCodec {
    static func parseToBytes(_ input: String, type: ScanValueType, isHex: Bool) -> Data? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        func cleanHex(_ s: String) -> String {
            s.hasPrefix("0x") || s.hasPrefix("0X") ? String(s.dropFirst(2)) : s
        }

        switch type {
        case .uint8:
            guard let v = UInt8(isHex ? cleanHex(trimmed) : trimmed, radix: isHex ? 16 : 10) else { return nil }
            return Data([v])
        case .int8:
            if isHex {
                guard let v = UInt8(cleanHex(trimmed), radix: 16) else { return nil }
                return Data([v])
            }
            guard let v = Int8(trimmed) else { return nil }
            return Data([UInt8(bitPattern: v)])
        case .uint16:
            guard let v = UInt16(isHex ? cleanHex(trimmed) : trimmed, radix: isHex ? 16 : 10) else { return nil }
            return withUnsafeBytes(of: v.littleEndian) { Data($0) }
        case .int16:
            if isHex {
                guard let v = UInt16(cleanHex(trimmed), radix: 16) else { return nil }
                return withUnsafeBytes(of: v.littleEndian) { Data($0) }
            }
            guard let v = Int16(trimmed) else { return nil }
            return withUnsafeBytes(of: v.littleEndian) { Data($0) }
        case .uint32:
            guard let v = UInt32(isHex ? cleanHex(trimmed) : trimmed, radix: isHex ? 16 : 10) else { return nil }
            return withUnsafeBytes(of: v.littleEndian) { Data($0) }
        case .int32:
            if isHex {
                guard let v = UInt32(cleanHex(trimmed), radix: 16) else { return nil }
                return withUnsafeBytes(of: v.littleEndian) { Data($0) }
            }
            guard let v = Int32(trimmed) else { return nil }
            return withUnsafeBytes(of: v.littleEndian) { Data($0) }
        case .uint64:
            guard let v = UInt64(isHex ? cleanHex(trimmed) : trimmed, radix: isHex ? 16 : 10) else { return nil }
            return withUnsafeBytes(of: v.littleEndian) { Data($0) }
        case .int64:
            if isHex {
                guard let v = UInt64(cleanHex(trimmed), radix: 16) else { return nil }
                return withUnsafeBytes(of: v.littleEndian) { Data($0) }
            }
            guard let v = Int64(trimmed) else { return nil }
            return withUnsafeBytes(of: v.littleEndian) { Data($0) }
        case .float:
            guard let v = Float(trimmed) else { return nil }
            return withUnsafeBytes(of: v.bitPattern.littleEndian) { Data($0) }
        case .double:
            guard let v = Double(trimmed) else { return nil }
            return withUnsafeBytes(of: v.bitPattern.littleEndian) { Data($0) }
        case .string:
            return trimmed.data(using: .utf8)
        case .byteArray:
            let tokens = trimmed
                .replacingOccurrences(of: "-", with: " ")
                .split(whereSeparator: { $0.isWhitespace })
            var bytes = Data()
            if tokens.count == 1 && tokens[0].count > 2 && tokens[0].count % 2 == 0 {
                let s = String(tokens[0])
                var idx = s.startIndex
                while idx < s.endIndex {
                    let next = s.index(idx, offsetBy: 2)
                    guard let b = UInt8(s[idx..<next], radix: 16) else { return nil }
                    bytes.append(b)
                    idx = next
                }
                return bytes
            }
            for t in tokens {
                guard let b = UInt8(t, radix: 16) else { return nil }
                bytes.append(b)
            }
            return bytes.isEmpty ? nil : bytes
        }
    }

    static func parseAOBPattern(_ input: String) -> [(byte: UInt8, isWildcard: Bool)]? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace })
        var pattern: [(UInt8, Bool)] = []
        if tokens.count == 1 && tokens[0].count > 2 && tokens[0].count % 2 == 0 {
            let s = String(tokens[0])
            var idx = s.startIndex
            while idx < s.endIndex {
                let next = s.index(idx, offsetBy: 2)
                let pair = String(s[idx..<next])
                if pair == "??" || pair == "**" {
                    pattern.append((0, true))
                } else if let b = UInt8(pair, radix: 16) {
                    pattern.append((b, false))
                } else {
                    return nil
                }
                idx = next
            }
            return pattern
        }
        for t in tokens {
            let s = String(t)
            if s == "?" || s == "??" || s == "*" || s == "**" {
                pattern.append((0, true))
            } else if let b = UInt8(s, radix: 16) {
                pattern.append((b, false))
            } else {
                return nil
            }
        }
        return pattern.isEmpty ? nil : pattern
    }

    static func format(bytes: Data, type: ScanValueType, isHex: Bool) -> String {
        switch type {
        case .uint8:
            guard bytes.count >= 1 else { return "-" }
            let v = bytes[bytes.startIndex]
            return isHex ? String(format: "%02X", v) : "\(v)"
        case .int8:
            guard bytes.count >= 1 else { return "-" }
            let v = Int8(bitPattern: bytes[bytes.startIndex])
            return isHex ? String(format: "%02X", UInt8(bitPattern: v)) : "\(v)"
        case .uint16:
            guard bytes.count >= 2 else { return "-" }
            let v = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }.littleEndian
            return isHex ? String(format: "%04X", v) : "\(v)"
        case .int16:
            guard bytes.count >= 2 else { return "-" }
            let v = Int16(littleEndian: bytes.withUnsafeBytes { $0.loadUnaligned(as: Int16.self) })
            return isHex ? String(format: "%04X", UInt16(bitPattern: v)) : "\(v)"
        case .uint32:
            guard bytes.count >= 4 else { return "-" }
            let v = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
            return isHex ? String(format: "%08X", v) : "\(v)"
        case .int32:
            guard bytes.count >= 4 else { return "-" }
            let v = Int32(littleEndian: bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
            return isHex ? String(format: "%08X", UInt32(bitPattern: v)) : "\(v)"
        case .uint64:
            guard bytes.count >= 8 else { return "-" }
            let v = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
            return isHex ? String(format: "%016llX", v) : "\(v)"
        case .int64:
            guard bytes.count >= 8 else { return "-" }
            let v = Int64(littleEndian: bytes.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) })
            return isHex ? String(format: "%016llX", UInt64(bitPattern: v)) : "\(v)"
        case .float:
            guard bytes.count >= 4 else { return "-" }
            let bits = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
            let v = Float(bitPattern: bits)
            return String(format: "%.4g", v)
        case .double:
            guard bytes.count >= 8 else { return "-" }
            let bits = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
            let v = Double(bitPattern: bits)
            return String(format: "%.6g", v)
        case .byteArray:
            return bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        case .string:
            if let nullIdx = bytes.firstIndex(of: 0) {
                return String(data: bytes[..<nullIdx], encoding: .utf8) ?? ""
            }
            return String(data: bytes, encoding: .utf8) ?? ""
        }
    }

    static func parseAddress(_ str: String) -> UInt64? {
        var s = str.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("0x") || s.hasPrefix("0X") {
            s = String(s.dropFirst(2))
        }
        return UInt64(s, radix: 16)
    }
}

enum CHTFileCodec {
    static func exportCHT(processName: String, titleID: String, cheats: [CheatEntry]) -> String {
        var lines: [String] = []
        lines.append("1.5|\(processName)|\(titleID)|1.0|1")
        for c in cheats {
            let lockFlag = c.isLocked ? "1" : "0"
            let typeStr = c.valueType.shortName
            let addrHex = String(format: "%llX", c.address)
            let valHex = c.isHex ? "1" : "0"
            if c.pointerOffsets.isEmpty {
                lines.append("data|\(c.sectionName)|\(addrHex)|\(typeStr)|\(c.valueString)|\(lockFlag)|\(c.description)|\(valHex)|\(c.group)")
            } else {
                let offs = c.pointerOffsets.map { String(format: "%llX", $0) }.joined(separator: ",")
                lines.append("pointer|\(c.sectionName)|\(addrHex)|\(offs)|\(typeStr)|\(c.valueString)|\(lockFlag)|\(c.description)|\(valHex)|\(c.group)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func importCHT(_ content: String) -> [CheatEntry] {
        var result: [CheatEntry] = []
        let lines = content.components(separatedBy: .newlines)
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let parts = line.components(separatedBy: "|")
            guard parts.count >= 6 else { continue }
            if parts[0] == "data" {
                let section = parts[1]
                guard let addr = UInt64(parts[2], radix: 16) else { continue }
                let vtype = mapType(parts[3])
                let valStr = parts[4]
                let locked = parts[5] == "1" || parts[5].lowercased() == "true"
                let desc = parts.count > 6 ? parts[6] : "Cheat"
                let isHex = parts.count > 7 ? (parts[7] == "1" || parts[7].lowercased() == "true") : false
                let group = parts.count > 8 ? parts[8] : ""
                result.append(CheatEntry(
                    isLocked: locked,
                    description: desc,
                    address: addr,
                    sectionName: section,
                    valueType: vtype,
                    valueString: valStr,
                    isHex: isHex,
                    group: group
                ))
            } else if parts[0] == "pointer", parts.count >= 8 {
                let section = parts[1]
                guard let addr = UInt64(parts[2], radix: 16) else { continue }
                let offs = parts[3].split(separator: ",").compactMap { Int64($0, radix: 16) }
                let vtype = mapType(parts[4])
                let valStr = parts[5]
                let locked = parts[6] == "1" || parts[6].lowercased() == "true"
                let desc = parts.count > 7 ? parts[7] : "Pointer Cheat"
                let isHex = parts.count > 8 ? (parts[8] == "1" || parts[8].lowercased() == "true") : false
                let group = parts.count > 9 ? parts[9] : ""
                result.append(CheatEntry(
                    isLocked: locked,
                    description: desc,
                    address: addr,
                    sectionName: section,
                    valueType: vtype,
                    valueString: valStr,
                    isHex: isHex,
                    group: group,
                    pointerOffsets: offs
                ))
            }
        }
        return result
    }

    private static func mapType(_ str: String) -> ScanValueType {
        let lower = str.lowercased()
        if lower.contains("1 byte") || lower == "byte" || lower == "uint8" { return .uint8 }
        if lower == "int8" { return .int8 }
        if lower.contains("2 byte") || lower == "uint16" { return .uint16 }
        if lower == "int16" { return .int16 }
        if lower.contains("4 byte") || lower == "uint32" { return .uint32 }
        if lower == "int32" { return .int32 }
        if lower.contains("8 byte") || lower == "uint64" { return .uint64 }
        if lower == "int64" { return .int64 }
        if lower.contains("float") { return .float }
        if lower.contains("double") { return .double }
        if lower.contains("hex") || lower.contains("array") { return .byteArray }
        if lower.contains("string") { return .string }
        return .uint32
    }
}
