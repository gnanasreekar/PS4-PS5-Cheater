import Foundation
import Darwin

struct TurboScanCaps: Sendable {
    let version: UInt32
    let engines: UInt32
    let maxThreads: UInt32

    var supportsResidentSegments: Bool { (engines & 0x14) == 0x14 }
    var supportsAliasing: Bool { (engines & 0x02) != 0 }
    var supportsSnapshot: Bool { (engines & 0x08) != 0 }
    var supportsFloatPolicy: Bool { (engines & 0x400) != 0 }
    var supportsRescanAliasing: Bool { (engines & 0x200) != 0 }
}

struct TurboScanSegment: Sendable {
    let address: UInt64
    let length: UInt32
}

struct TurboScanRecord: Sendable {
    let address: UInt64
    let currentBytes: Data
    let previousBytes: Data
}

enum PS4DebugError: LocalizedError {
    case notConnected
    case invalidIP(String)
    case socketCreateFailed(Int32)
    case connectFailed(String)
    case sendFailed(String)
    case receiveFailed(String)
    case disconnected
    case statusError(UInt32, String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to console."
        case .invalidIP(let ip):
            return "Invalid IP address: \(ip)"
        case .socketCreateFailed(let code):
            return "Failed to create socket (errno \(code))."
        case .connectFailed(let msg):
            return "Connection failed: \(msg)"
        case .sendFailed(let msg):
            return "Send failed: \(msg)"
        case .receiveFailed(let msg):
            return "Receive failed: \(msg)"
        case .disconnected:
            return "Console closed the connection."
        case .statusError(let code, let ctx):
            return String(format: "debug error 0x%08X (%@)", code, ctx)
        }
    }
}

actor PS4DebugClient {
    private static let ps4dbgPort: UInt16 = 744
    private static let broadcastPort: UInt16 = 1010
    private static let broadcastMagic: UInt32 = 0xFFFFAAAA
    private static let cmdPacketMagic: UInt32 = 0xFFAABBCC
    private static let authMagic: UInt32 = 0xBB40E64D
    private static let netMaxLength: Int = 0x20000 // 128 KB

    private enum Cmd: UInt32 {
        case version = 0xBD000001
        case extFWVersion = 0xBD000500
        case branding = 0xBD000501

        case procList = 0xBDAA0001
        case procRead = 0xBDAA0002
        case procWrite = 0xBDAA0003
        case procMaps = 0xBDAA0004
        case procScan = 0xBDAA0009
        case procInfo = 0xBDAA000A

        case procAuth = 0xBDAACCFF
        case turboCaps = 0xBDAACC10
        case turboStart = 0xBDAACC11
        case turboCount = 0xBDAACC12
        case turboGet = 0xBDAACC13
        case turboEnd = 0xBDAACC14
        case turboCancel = 0xBDAACC17

        case consoleEnd = 0xBDDD0002
        case consolePrint = 0xBDDD0003
        case consoleNotify = 0xBDDD0004
    }

    private static let cmdSuccess: UInt32 = 0x80000000

    private let fdLock = NSLock()
    private nonisolated(unsafe) var activeFD: Int32 = -1

    private var fd: Int32 = -1
    private(set) var isConnected: Bool = false
    private(set) var versionString: String = ""
    private(set) var brandingString: String = ""
    private(set) var turboCaps: TurboScanCaps?
    private(set) var isScanAuthenticated: Bool = false
    private(set) var connectedHost: String = ""
    private(set) var connectedPort: UInt16 = 744

    // MARK: - Connection

    func connect(ip: String, port: UInt16 = 744, timeoutSeconds: Int = 10) throws {
        disconnectQuietly()

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian

        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else {
            throw PS4DebugError.invalidIP(ip)
        }

        var lastErrno: Int32 = 0
        var connectedSock: Int32 = -1

        for attempt in 0..<5 {
            let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard sock >= 0 else {
                throw PS4DebugError.socketCreateFailed(errno)
            }

            var noDelay: Int32 = 1
            setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &noDelay, socklen_t(MemoryLayout<Int32>.size))

            var bufSize = Int32(Self.netMaxLength)
            setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

            var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            let res = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if res == 0 {
                connectedSock = sock
                break
            }
            lastErrno = errno
            Darwin.close(sock)
            if (lastErrno == EHOSTUNREACH || lastErrno == ENETUNREACH || lastErrno == EPERM) && attempt < 4 {
                usleep(500_000)
                continue
            }
            throw PS4DebugError.connectFailed(String(cString: strerror(lastErrno)))
        }

        guard connectedSock >= 0 else {
            throw PS4DebugError.connectFailed(String(cString: strerror(lastErrno)))
        }

        fdLock.lock()
        activeFD = connectedSock
        fdLock.unlock()

        self.fd = connectedSock
        self.isConnected = true
        self.versionString = ""
        self.brandingString = ""
        self.turboCaps = nil
        self.isScanAuthenticated = false
        self.connectedHost = ip
        self.connectedPort = port
    }

    func disconnect() {
        if isConnected && fd >= 0 {
            try? sendCMDPacket(.consoleEnd, payload: Data())
        }
        disconnectQuietly()
    }

    nonisolated func forceAbort() {
        fdLock.lock()
        let cur = activeFD
        activeFD = -1
        fdLock.unlock()
        if cur >= 0 {
            Darwin.shutdown(cur, SHUT_RDWR)
            Darwin.close(cur)
        }
    }

    private func disconnectQuietly() {
        fdLock.lock()
        let cur = activeFD
        activeFD = -1
        fdLock.unlock()

        let toClose = cur >= 0 ? cur : fd
        if toClose >= 0 {
            Darwin.shutdown(toClose, SHUT_RDWR)
            Darwin.close(toClose)
        }
        fd = -1
        isConnected = false
        turboCaps = nil
        isScanAuthenticated = false
    }

    // MARK: - Discovery & Payload

    static func findPlayStation(timeoutMs: Int = 600) -> String? {
        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return nil }
        defer { Darwin.close(sock) }

        var broadcastEnable: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &broadcastEnable, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: timeoutMs / 1000, tv_usec: Int32((timeoutMs % 1000) * 1000))
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var dest = sockaddr_in()
        dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        dest.sin_family = sa_family_t(AF_INET)
        dest.sin_port = broadcastPort.bigEndian
        dest.sin_addr.s_addr = INADDR_BROADCAST

        var magic = broadcastMagic.littleEndian
        let sent = withUnsafeBytes(of: &magic) { rawBuf in
            withUnsafePointer(to: &dest) { destPtr in
                destPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.sendto(sock, rawBuf.baseAddress, rawBuf.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == 4 else { return nil }

        var resp = [UInt8](repeating: 0, count: 64)
        var from = sockaddr_in()
        var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &from) { fromPtr in
            fromPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.recvfrom(sock, &resp, resp.count, 0, saPtr, &fromLen)
            }
        }
        guard n >= 4 else { return nil }
        let respMagic = resp.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
        guard respMagic == broadcastMagic else { return nil }

        var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        var sinAddr = from.sin_addr
        let ok = ipBuf.withUnsafeMutableBufferPointer { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return inet_ntop(AF_INET, &sinAddr, base, socklen_t(INET_ADDRSTRLEN)) != nil
        }
        guard ok else { return nil }
        return ipBuf.withUnsafeBufferPointer { buf -> String? in
            guard let base = buf.baseAddress else { return nil }
            return String(validatingCString: base)
        }
    }

    static func sendPayload(ip: String, port: UInt16, payloadData: Data) throws {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard sock >= 0 else {
            throw PS4DebugError.socketCreateFailed(errno)
        }
        defer {
            Darwin.shutdown(sock, SHUT_RDWR)
            Darwin.close(sock)
        }

        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian

        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else {
            throw PS4DebugError.invalidIP(ip)
        }

        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard res == 0 else {
            throw PS4DebugError.connectFailed(String(cString: strerror(errno)))
        }

        var offset = 0
        let total = payloadData.count
        try payloadData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while offset < total {
                let chunk = min(netMaxLength, total - offset)
                let sent = Darwin.send(sock, base.advanced(by: offset), chunk, 0)
                if sent <= 0 {
                    throw PS4DebugError.sendFailed(String(cString: strerror(errno)))
                }
                offset += sent
            }
        }
    }

    // MARK: - Low-level framing

    private func ensureConnected() throws {
        guard isConnected, fd >= 0 else {
            throw PS4DebugError.notConnected
        }
    }

    private func setReceiveTimeout(_ seconds: Int) {
        guard fd >= 0 else { return }
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func sendAll(_ data: Data) throws {
        var offset = 0
        let total = data.count
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while offset < total {
                let chunk = min(Self.netMaxLength, total - offset)
                let sent = Darwin.send(fd, base.advanced(by: offset), chunk, 0)
                if sent <= 0 {
                    throw PS4DebugError.sendFailed(String(cString: strerror(errno)))
                }
                offset += sent
            }
        }
    }

    private func receiveAll(_ length: Int) throws -> Data {
        if length == 0 { return Data() }
        var buffer = Data(count: length)
        var offset = 0
        try buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while offset < length {
                let chunk = min(Self.netMaxLength, length - offset)
                let recvd = Darwin.recv(fd, base.advanced(by: offset), chunk, 0)
                if recvd == 0 {
                    disconnectQuietly()
                    throw PS4DebugError.disconnected
                }
                if recvd < 0 {
                    throw PS4DebugError.receiveFailed(String(cString: strerror(errno)))
                }
                offset += recvd
            }
        }
        return buffer
    }

    private func sendCMDPacket(_ cmd: Cmd, payload: Data) throws {
        try ensureConnected()
        var header = Data(capacity: 12)
        header.appendLE(Self.cmdPacketMagic)
        header.appendLE(cmd.rawValue)
        header.appendLE(UInt32(payload.count))
        try sendAll(header)
        if !payload.isEmpty {
            try sendAll(payload)
        }
    }

    private func checkStatus(_ context: String = "") throws {
        let data = try receiveAll(4)
        let status = data.loadLE(UInt32.self, at: 0)
        if status != Self.cmdSuccess {
            throw PS4DebugError.statusError(status, context)
        }
    }

    // MARK: - Console & Capability Probes

    func getConsoleDebugVersion() throws -> String {
        if !versionString.isEmpty { return versionString }
        try sendCMDPacket(.version, payload: Data())
        let lenData = try receiveAll(4)
        let len = Int(lenData.loadLE(Int32.self, at: 0))
        guard len >= 0 && len < 4096 else {
            throw PS4DebugError.receiveFailed("Invalid version length \(len)")
        }
        let strData = try receiveAll(len)
        let ver = Self.readCString(from: strData, offset: 0, maxLen: len)
        self.versionString = ver
        return ver
    }

    func setInheritedTurboAuth(caps: TurboScanCaps) {
        self.turboCaps = caps
        self.isScanAuthenticated = true
    }

    /// Probes TurboScan capabilities and authenticates scan access on ps5debug-NG.
    /// Safe against older ps4debug payloads (reconnects cleanly if unsupported).
    func probeAndAuthTurboScan() -> TurboScanCaps? {
        if let existing = turboCaps, isScanAuthenticated {
            return existing
        }
        let savedHost = connectedHost
        let savedPort = connectedPort

        do {
            setReceiveTimeout(2)
            try sendCMDPacket(.turboCaps, payload: Data())
            try checkStatus("turboCaps")
            let capsData = try receiveAll(16)
            let caps = TurboScanCaps(
                version: capsData.loadLE(UInt32.self, at: 0),
                engines: capsData.loadLE(UInt32.self, at: 4),
                maxThreads: capsData.loadLE(UInt32.self, at: 8)
            )

            // Authenticate scan operations (CMD_PROC_AUTH)
            var authPkt = Data(capacity: 8)
            authPkt.appendLE(Self.authMagic)
            authPkt.appendLE(UInt32(2)) // scan-enabled flag
            try sendCMDPacket(.procAuth, payload: authPkt)
            try checkStatus("procAuth magic")

            let chLenData = try receiveAll(2)
            let chLen = Int(chLenData.loadLE(UInt16.self, at: 0))
            let challenge = try receiveAll(chLen)
            let keystream = Self.generateAuthKeystream()
            var response = Data(count: chLen)
            for i in 0..<chLen {
                response[i] = challenge[i] ^ keystream[i & 0xFF]
            }
            try sendAll(response)
            try checkStatus("procAuth response")

            setReceiveTimeout(10)
            self.turboCaps = caps
            self.isScanAuthenticated = true

            // Optional branding read (best-effort)
            if brandingString.isEmpty {
                try? sendCMDPacket(.branding, payload: Data())
                if let bLenData = try? receiveAll(4) {
                    let bLen = Int(bLenData.loadLE(Int32.self, at: 0))
                    if bLen > 0 && bLen < 256, let bData = try? receiveAll(bLen) {
                        self.brandingString = Self.readCString(from: bData, offset: 0, maxLen: bLen)
                    }
                }
            }
            return caps
        } catch {
            // Older server closed or rejected the extended opcode; restore clean connection
            if !savedHost.isEmpty {
                try? connect(ip: savedHost, port: savedPort)
                _ = try? getConsoleDebugVersion()
            }
            return nil
        }
    }

    private static func generateAuthKeystream() -> [UInt8] {
        var s1: UInt32 = 200
        var s2: UInt32 = 300
        var s3: UInt32 = 400
        var s4: UInt32 = 500
        var out = [UInt8](repeating: 0, count: 256)
        for i in 0..<256 {
            s1 = ((s1 << 18) & 0xFFF80000) ^ ((s1 ^ (s1 << 6)) >> 13)
            s2 = ((s2 << 2)  & 0xFFFFFFE0) ^ ((s2 ^ (s2 << 2)) >> 27)
            s3 = ((s3 << 7)  & 0xFFFFF800) ^ ((s3 ^ (s3 << 13)) >> 21)
            s4 = ((s4 << 13) & 0xFFF00000) ^ ((s4 ^ (s4 << 3)) >> 12)
            out[i] = UInt8(truncatingIfNeeded: s1 ^ s2 ^ s3 ^ s4)
        }
        return out
    }

    func notify(messageType: Int32 = 222, message: String) throws {
        let raw = Data((message + "\0").utf8)
        var payload = Data(capacity: 8)
        payload.appendLE(messageType)
        payload.appendLE(Int32(raw.count))
        try sendCMDPacket(.consoleNotify, payload: payload)
        try sendAll(raw)
        try checkStatus("notify")
    }

    func printSerial(_ message: String) throws {
        let raw = Data((message + "\0").utf8)
        var payload = Data(capacity: 4)
        payload.appendLE(Int32(raw.count))
        try sendCMDPacket(.consolePrint, payload: payload)
        try sendAll(raw)
        try checkStatus("print")
    }

    // MARK: - Process Commands

    func getProcessList() throws -> [ProcessItem] {
        try sendCMDPacket(.procList, payload: Data())
        try checkStatus("procList")
        let countData = try receiveAll(4)
        let count = Int(countData.loadLE(Int32.self, at: 0))
        let entrySize = 36
        let listData = try receiveAll(count * entrySize)
        var items: [ProcessItem] = []
        items.reserveCapacity(count)
        for i in 0..<count {
            let base = i * entrySize
            let name = Self.readCString(from: listData, offset: base, maxLen: 32)
            let pid = listData.loadLE(Int32.self, at: base + 32)
            items.append(ProcessItem(pid: pid, name: name))
        }
        return items
    }

    func getProcessInfo(pid: Int32) throws -> ProcessInfoModel {
        var payload = Data(capacity: 4)
        payload.appendLE(pid)
        try sendCMDPacket(.procInfo, payload: payload)
        try checkStatus("procInfo")
        let data = try receiveAll(188)
        let rpid = data.loadLE(Int32.self, at: 0)
        let name = Self.readCString(from: data, offset: 4, maxLen: 40)
        let path = Self.readCString(from: data, offset: 44, maxLen: 64)
        let titleID = Self.readCString(from: data, offset: 108, maxLen: 16)
        let contentID = Self.readCString(from: data, offset: 124, maxLen: 64)
        return ProcessInfoModel(pid: rpid, name: name, path: path, titleID: titleID, contentID: contentID)
    }

    func getProcessMaps(pid: Int32) throws -> [MemorySection] {
        var payload = Data(capacity: 4)
        payload.appendLE(pid)
        try sendCMDPacket(.procMaps, payload: payload)
        try checkStatus("procMaps")
        let countData = try receiveAll(4)
        let count = Int(countData.loadLE(Int32.self, at: 0))
        let entrySize = 58
        let data = try receiveAll(count * entrySize)
        var sections: [MemorySection] = []
        sections.reserveCapacity(count)
        for i in 0..<count {
            let base = i * entrySize
            let name = Self.readCString(from: data, offset: base, maxLen: 32)
            let start = data.loadLE(UInt64.self, at: base + 32)
            let end = data.loadLE(UInt64.self, at: base + 40)
            let offset = data.loadLE(UInt64.self, at: base + 48)
            let prot = UInt32(data.loadLE(UInt16.self, at: base + 56))
            let defaultSelected = (prot & 0x03) == 0x03
            sections.append(MemorySection(
                index: i,
                name: name,
                start: start,
                end: end,
                offset: offset,
                prot: prot,
                isSelected: defaultSelected
            ))
        }
        return sections
    }

    func readMemory(pid: Int32, address: UInt64, length: Int32) throws -> Data {
        var payload = Data(capacity: 16)
        payload.appendLE(pid)
        payload.appendLE(address)
        payload.appendLE(length)
        try sendCMDPacket(.procRead, payload: payload)
        try checkStatus("procRead")
        return try receiveAll(Int(length))
    }

    func writeMemory(pid: Int32, address: UInt64, data: Data) throws {
        var payload = Data(capacity: 16)
        payload.appendLE(pid)
        payload.appendLE(address)
        payload.appendLE(Int32(data.count))
        try sendCMDPacket(.procWrite, payload: payload)
        try checkStatus("procWrite header")
        try sendAll(data)
        try checkStatus("procWrite data")
    }

    func scanProcess(
        pid: Int32,
        valueType: ScanValueType,
        compareType: ScanCompareType,
        valueBytes: Data,
        extraValueBytes: Data? = nil
    ) throws -> [UInt64] {
        var payload = Data(capacity: 10)
        payload.appendLE(pid)
        payload.append(valueType.rawValue)
        payload.append(compareType.rawValue)
        let totalLen = Int32(valueBytes.count + (extraValueBytes?.count ?? 0))
        payload.appendLE(totalLen)

        try sendCMDPacket(.procScan, payload: payload)
        try checkStatus("procScan header")
        try sendAll(valueBytes)
        if let extra = extraValueBytes {
            try sendAll(extra)
        }
        setReceiveTimeout(120)
        defer { setReceiveTimeout(10) }
        try checkStatus("procScan data")

        var results: [UInt64] = []
        while true {
            let chunk = try receiveAll(8)
            let addr = chunk.loadLE(UInt64.self, at: 0)
            if addr == 0xFFFFFFFFFFFFFFFF {
                break
            }
            results.append(addr)
        }
        return results
    }

    // MARK: - TurboScan (ps5debug-NG)

    func turboScanStartKnown(
        pid: Int32,
        segments: [TurboScanSegment],
        valueType: ScanValueType,
        compareType: ScanCompareType,
        alignment: UInt8,
        valueBytes: Data,
        extraValueBytes: Data? = nil,
        aobMask: Data? = nil,
        flags: UInt32
    ) throws -> (stored: Bool, count: UInt64) {
        let totalValueLen = UInt32(valueBytes.count + (extraValueBytes?.count ?? 0))
        var pkt = Data(capacity: 27)
        pkt.appendLE(UInt32(bitPattern: pid))
        pkt.appendLE(UInt64(0))
        pkt.appendLE(UInt32(0))
        pkt.append(valueType.rawValue)
        pkt.append(compareType.rawValue)
        pkt.append(alignment)
        pkt.appendLE(totalValueLen)
        pkt.appendLE(flags)

        try sendCMDPacket(.turboStart, payload: pkt)
        try checkStatus("turboStart header")

        try sendAll(valueBytes)
        if let extra = extraValueBytes {
            try sendAll(extra)
        }
        if let mask = aobMask {
            try sendAll(mask)
        }

        setReceiveTimeout(180)
        defer { setReceiveTimeout(10) }

        try checkStatus("turboStart data")

        var segPayload = Data(capacity: 4 + segments.count * 12)
        segPayload.appendLE(UInt32(segments.count))
        for seg in segments {
            segPayload.appendLE(seg.address)
            segPayload.appendLE(seg.length)
        }
        try sendAll(segPayload)

        let summary = try receiveAll(12)
        let stored = summary.loadLE(UInt32.self, at: 0)
        let count = summary.loadLE(UInt64.self, at: 4)

        if stored == 0 {
            // Decline framing sends an immediate 0xFFFFFFFFFFFFFFFF sentinel before final CMD_SUCCESS
            let sentinelData = try receiveAll(8)
            _ = sentinelData
        }
        try checkStatus("turboStart end")
        return (stored != 0, count)
    }

    func turboScanStartSnapshot(
        pid: Int32,
        segments: [TurboScanSegment],
        valueType: ScanValueType,
        alignment: UInt8,
        flags: UInt32,
        progress: @Sendable (Double, String) -> Void
    ) throws -> (ok: Bool, count: UInt64) {
        var pkt = Data(capacity: 27)
        pkt.appendLE(UInt32(bitPattern: pid))
        pkt.appendLE(UInt64(0))
        pkt.appendLE(UInt32(0))
        pkt.append(valueType.rawValue)
        pkt.append(ScanCompareType.unknownInitialValue.rawValue)
        pkt.append(alignment)
        pkt.appendLE(UInt32(0))
        pkt.appendLE(flags)

        try sendCMDPacket(.turboStart, payload: pkt)
        try checkStatus("turboSnap header")

        setReceiveTimeout(300)
        defer { setReceiveTimeout(10) }

        try checkStatus("turboSnap data")

        var segPayload = Data(capacity: 4 + segments.count * 12)
        segPayload.appendLE(UInt32(segments.count))
        for seg in segments {
            segPayload.appendLE(seg.address)
            segPayload.appendLE(seg.length)
        }
        try sendAll(segPayload)

        let planData = try receiveAll(16)
        let totalBytes = planData.loadLE(UInt64.self, at: 8)

        while true {
            let progData = try receiveAll(8)
            let bytesDone = progData.loadLE(UInt64.self, at: 0)
            if bytesDone == 0xFFFFFFFFFFFFFFFF { break }
            let frac = totalBytes > 0 ? min(0.99, Double(bytesDone) / Double(totalBytes)) : 0.5
            let doneMB = bytesDone / (1024 * 1024)
            let totMB = totalBytes / (1024 * 1024)
            progress(frac, "Snapshotting on console (\(doneMB)/\(totMB) MB)...")
        }

        let summary = try receiveAll(12)
        let snapOk = summary.loadLE(UInt32.self, at: 0)
        let count = summary.loadLE(UInt64.self, at: 4)
        try checkStatus("turboSnap end")
        return (snapOk != 0, count)
    }

    func turboScanCount(
        pid: Int32,
        valueType: ScanValueType,
        compareType: ScanCompareType,
        valueBytes: Data?,
        extraValueBytes: Data?,
        aobMask: Data?,
        declaredLenData: UInt32,
        flags: UInt32,
        progress: @Sendable (Double, String) -> Void
    ) throws -> UInt64 {
        var pkt = Data(capacity: 22)
        pkt.appendLE(UInt32(bitPattern: pid))
        pkt.appendLE(UInt64(0))
        pkt.append(valueType.rawValue)
        pkt.append(compareType.rawValue)
        pkt.appendLE(declaredLenData)
        pkt.appendLE(flags)

        try sendCMDPacket(.turboCount, payload: pkt)
        try checkStatus("turboCount header")

        if let v = valueBytes, !v.isEmpty {
            try sendAll(v)
        }
        if let extra = extraValueBytes, !extra.isEmpty {
            try sendAll(extra)
        }
        if let mask = aobMask, !mask.isEmpty {
            try sendAll(mask)
        }

        setReceiveTimeout(180)
        defer { setReceiveTimeout(10) }

        while true {
            let progData = try receiveAll(8)
            let scanned = progData.loadLE(UInt64.self, at: 0)
            if scanned == 0xFFFFFFFFFFFFFFFF { break }
            progress(0.5, "Filtering on console...")
        }

        let countData = try receiveAll(8)
        let newCount = countData.loadLE(UInt64.self, at: 0)
        try checkStatus("turboCount end")
        return newCount
    }

    func turboScanGet(startIndex: UInt32, count: UInt32, valueLength: Int) throws -> [TurboScanRecord] {
        var pkt = Data(capacity: 12)
        pkt.appendLE(startIndex)
        pkt.appendLE(count)
        pkt.appendLE(UInt32(0))

        try sendCMDPacket(.turboGet, payload: pkt)
        try checkStatus("turboGet header")

        let hdrData = try receiveAll(4)
        let hdr = hdrData.loadLE(UInt32.self, at: 0)
        let actual = Int(hdr & 0x7FFFFFFF)
        let hasFirst = (hdr & 0x80000000) != 0
        let stride = 8 + valueLength * (hasFirst ? 3 : 2)

        let raw = actual > 0 ? try receiveAll(actual * stride) : Data()
        try checkStatus("turboGet end")

        var records: [TurboScanRecord] = []
        records.reserveCapacity(actual)
        for i in 0..<actual {
            let base = i * stride
            let addr = raw.loadLE(UInt64.self, at: base)
            let cur = Data(raw[(base + 8)..<(base + 8 + valueLength)])
            let prev = Data(raw[(base + 8 + valueLength)..<(base + 8 + 2 * valueLength)])
            records.append(TurboScanRecord(address: addr, currentBytes: cur, previousBytes: prev))
        }
        return records
    }

    func turboScanEnd() {
        guard isConnected, isScanAuthenticated else { return }
        try? sendCMDPacket(.turboEnd, payload: Data())
        _ = try? receiveAll(4)
    }

    static func sendTurboCancel(ip: String, port: UInt16, pid: Int32) {
        let cancelClient = PS4DebugClient()
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard sock >= 0 else { return }
        defer {
            Darwin.shutdown(sock, SHUT_RDWR)
            Darwin.close(sock)
        }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return }
        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard res == 0 else { return }
        _ = cancelClient

        var pkt = Data(capacity: 16)
        pkt.appendLE(cmdPacketMagic)
        pkt.appendLE(Cmd.turboCancel.rawValue)
        pkt.appendLE(UInt32(4))
        pkt.appendLE(UInt32(bitPattern: pid))
        pkt.withUnsafeBytes { rawBuf in
            if let base = rawBuf.baseAddress {
                _ = Darwin.send(sock, base, rawBuf.count, 0)
            }
        }
        var resp = [UInt8](repeating: 0, count: 4)
        _ = Darwin.recv(sock, &resp, 4, 0)
    }

    private static func readCString(from data: Data, offset: Int, maxLen: Int) -> String {
        guard offset < data.count else { return "" }
        let end = min(offset + maxLen, data.count)
        let slice = data[offset..<end]
        if let nullIndex = slice.firstIndex(of: 0) {
            return String(decoding: data[offset..<nullIndex], as: UTF8.self)
        }
        return String(decoding: slice, as: UTF8.self)
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    func loadLE<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        let slice = self[offset..<(offset + MemoryLayout<T>.size)]
        return T(littleEndian: slice.withUnsafeBytes { $0.loadUnaligned(as: T.self) })
    }
}
