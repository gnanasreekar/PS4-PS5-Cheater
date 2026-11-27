import Foundation
import SwiftUI
import AppKit

enum AppTab: String, CaseIterable, Identifiable {
    case scan = "Memory Scan"
    case cheats = "Cheat List"
    case hex = "Hex Editor"
    case pointer = "Pointer Finder"
    case console = "Console & Log"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .scan: return "magnifyingglass"
        case .cheats: return "list.bullet.rectangle"
        case .hex: return "number.square"
        case .pointer: return "point.topleft.down.curvedto.point.bottomright.up"
        case .console: return "terminal"
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    // Connection
    @Published var ps4IP: String = UserDefaults.standard.string(forKey: "ps4IP") ?? "192.168.1.100"
    @Published var isConnected: Bool = false
    @Published var ps4DebugVersion: String = ""
    @Published var turboScanSummary: String = ""
    @Published var isBusy: Bool = false
    @Published var activeTab: AppTab = .scan
    @Published var showPayloadSheet: Bool = false

    // Processes & Sections
    @Published var processes: [ProcessItem] = []
    @Published var selectedProcess: ProcessItem?
    @Published var processInfo: ProcessInfoModel?
    @Published var sections: [MemorySection] = []
    @Published var sectionFilterText: String = ""
    @Published var sectionProtFilter: String = "All"
    @Published var filterSystemAndLarge: Bool = false
    @Published var lastClickedSectionIndex: Int?

    // Scan
    @Published var scanValueType: ScanValueType = .uint32
    @Published var scanCompareType: ScanCompareType = .exactValue
    @Published var scanPrimaryInput: String = ""
    @Published var scanSecondaryInput: String = ""
    @Published var scanIsHex: Bool = false
    @Published var scanAlignment: Int = 4
    @Published var scanExecutionMode: ScanExecutionMode = .auto
    @Published var hasFirstScanned: Bool = false
    @Published var isScanning: Bool = false
    @Published var scanProgress: Double = 0
    @Published var scanElapsedSeconds: Double = 0
    @Published var scanStatusText: String = "Ready"
    @Published var scanTotalHitCount: UInt64 = 0
    @Published var scanResults: [ScanResult] = []
    @Published var selectedResultIDs: Set<UInt64> = []

    // Cheat List
    @Published var cheats: [CheatEntry] = []
    @Published var selectedCheatIDs: Set<UUID> = []
    @Published var freezeIntervalMs: Double = 250
    @Published var isFreezeActive: Bool = true

    // Hex Editor
    @Published var hexAddressInput: String = ""
    @Published var hexLength: Int = 512
    @Published var hexOriginalData: Data = Data()
    @Published var hexEditedBytes: [Int: UInt8] = [:]
    @Published var hexBaseAddress: UInt64 = 0
    @Published var hexSearchInput: String = ""
    @Published var hexSearchMatchOffset: Int?

    // Pointer Finder
    @Published var pointerTargetInput: String = ""
    @Published var pointerMaxDepth: Int = 2
    @Published var pointerMaxOffsetHex: String = "1000"
    @Published var pointerChains: [PointerChain] = []
    @Published var isFindingPointers: Bool = false
    @Published var pointerProgress: Double = 0
    @Published var pointerStatusText: String = "Ready"

    // Logs
    @Published var logs: [String] = []

    let client = PS4DebugClient()
    let scanner = MemoryScanner()
    private var scanTask: Task<Void, Never>?
    private var scanElapsedTimer: Timer?
    private var scanStartTime: Date?
    private var pointerTask: Task<Void, Never>?
    private var freezeTimer: Timer?

    init() {
        startFreezeTimer()
    }

    func log(_ message: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        logs.append("[\(df.string(from: Date()))] \(message)")
        if logs.count > 500 {
            logs.removeFirst(logs.count - 500)
        }
    }

    // MARK: - Filtered Sections & Counters

    var filteredSections: [MemorySection] {
        sections.filter { sec in
            let matchesText = sectionFilterText.isEmpty ||
                sec.name.localizedCaseInsensitiveContains(sectionFilterText) ||
                sec.startHex.localizedCaseInsensitiveContains(sectionFilterText)
            let matchesProt: Bool
            switch sectionProtFilter {
            case "RW": matchesProt = sec.isReadable && sec.isWritable
            case "R": matchesProt = sec.isReadable
            case "RX": matchesProt = sec.isReadable && sec.isExecutable
            case "Selected": matchesProt = sec.isSelected
            default: matchesProt = true
            }
            return matchesText && matchesProt
        }
    }

    var selectedSectionCount: Int {
        sections.reduce(0) { $0 + ($1.isSelected ? 1 : 0) }
    }

    var totalSectionCount: Int {
        sections.count
    }

    var selectedMemoryFormatted: String {
        let total = sections.reduce(UInt64(0)) { $0 + ($1.isSelected ? $1.length : 0) }
        return ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .memory)
    }

    private static let systemSectionPrefixes = [
        "libSce", "libc.prx", "libkernel", "SceShell", "SceLib", "SceNp",
        "SceVoice", "SceFios", "SceVdec", "SceAgc", "SceGnm", "SceTts",
        "SceContent", "SceKernel", "SceTextToSpeech"
    ]

    private func isFilteredOutSection(_ s: MemorySection) -> Bool {
        if !s.isReadable || !s.isWritable || s.length == 0 { return true }
        if s.length >= 256 * 1024 * 1024 { return true }
        if s.name.isEmpty { return true }
        for prefix in Self.systemSectionPrefixes {
            if s.name.hasPrefix(prefix) { return true }
        }
        return false
    }

    func toggleSection(_ section: MemorySection, shiftPressed: Bool) {
        guard let targetIdx = sections.firstIndex(where: { $0.id == section.id }) else { return }

        if shiftPressed, let anchorIdx = lastClickedSectionIndex,
           let anchorFilteredPos = filteredSections.firstIndex(where: { $0.id == sections[anchorIdx].id }),
           let targetFilteredPos = filteredSections.firstIndex(where: { $0.id == section.id }) {
            // Inherit checked state of the first selected section in row order
            let lo = min(anchorFilteredPos, targetFilteredPos)
            let hi = max(anchorFilteredPos, targetFilteredPos)
            let firstState = filteredSections[lo].isSelected
            let idsToUpdate = Set(filteredSections[lo...hi].map { $0.id })
            for i in sections.indices where idsToUpdate.contains(sections[i].id) {
                sections[i].isSelected = firstState
            }
        } else {
            sections[targetIdx].isSelected.toggle()
            lastClickedSectionIndex = targetIdx
        }
    }

    func selectAllSections(_ selected: Bool) {
        let visibleIDs = Set(filteredSections.map { $0.id })
        for i in sections.indices where visibleIDs.contains(sections[i].id) {
            if selected && filterSystemAndLarge && isFilteredOutSection(sections[i]) {
                sections[i].isSelected = false
            } else {
                sections[i].isSelected = selected
            }
        }
    }

    func selectSmartRWSections() {
        let maxSectionBytes: UInt64 = 256 * 1024 * 1024
        for i in sections.indices {
            let s = sections[i]
            sections[i].isSelected = s.isReadable && s.isWritable && s.length > 0 && s.length < maxSectionBytes && !s.name.isEmpty && s.name != "(aux)"
        }
    }

    func selectAllRWUnder256MB() {
        let maxSectionBytes: UInt64 = 256 * 1024 * 1024
        for i in sections.indices {
            let s = sections[i]
            sections[i].isSelected = s.isReadable && s.isWritable && s.length > 0 && s.length < maxSectionBytes
        }
    }

    // MARK: - Connection & Discovery

    func discoverPS4() {
        Task {
            log("Broadcasting UDP discovery on port 1010...")
            let found = await Task.detached { PS4DebugClient.findPlayStation() }.value
            if let ip = found, !ip.isEmpty {
                ps4IP = ip
                UserDefaults.standard.set(ip, forKey: "ps4IP")
                log("Discovered PS4 at \(ip)")
            } else {
                log("No PS4 responded to UDP broadcast.")
            }
        }
    }

    func connect() {
        let ip = ps4IP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { return }
        UserDefaults.standard.set(ip, forKey: "ps4IP")
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                try await client.connect(ip: ip)
                let ver = (try? await client.getConsoleDebugVersion()) ?? "debug"
                let caps = await client.probeAndAuthTurboScan()
                let brand = await client.brandingString
                isConnected = true
                ps4DebugVersion = ver
                if let caps {
                    turboScanSummary = "TurboScan v\(caps.version) (\(caps.maxThreads)T)"
                    log("Connected to \(ip) (\(brand.isEmpty ? "ps5debug-NG \(ver)" : brand), \(turboScanSummary))")
                } else {
                    turboScanSummary = ""
                    log("Connected to \(ip) (debug \(ver))")
                }
                await refreshProcesses()
            } catch {
                isConnected = false
                turboScanSummary = ""
                log("Connect error: \(error.localizedDescription)")
            }
        }
    }

    func disconnect() {
        Task {
            await scanner.clearSnapshots(client: client)
            await client.disconnect()
            isConnected = false
            ps4DebugVersion = ""
            turboScanSummary = ""
            processes = []
            selectedProcess = nil
            processInfo = nil
            sections = []
            log("Disconnected from console.")
        }
    }

    func sendPayload(url: URL, port: UInt16) {
        let ip = ps4IP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                let data = try Data(contentsOf: url)
                try await Task.detached {
                    try PS4DebugClient.sendPayload(ip: ip, port: port, payloadData: data)
                }.value
                log("Sent payload \(url.lastPathComponent) (\(data.count) bytes) to \(ip):\(port)")
            } catch {
                log("Payload send error: \(error.localizedDescription)")
            }
        }
    }

    func sendNotify(_ message: String) {
        Task {
            do {
                try await client.notify(message: message)
                log("Sent notification: \(message)")
            } catch {
                log("Notify error: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Processes & Maps

    func refreshProcesses() async {
        guard isConnected else { return }
        do {
            let list = try await client.getProcessList()
            processes = list
            log("Loaded \(list.count) processes.")
            if let current = selectedProcess, let matched = list.first(where: { $0.pid == current.pid }) {
                selectedProcess = matched
            } else if let eboot = list.first(where: { $0.name.lowercased().contains("eboot.bin") }) {
                await selectProcess(eboot)
            }
        } catch {
            log("Failed to list processes: \(error.localizedDescription)")
        }
    }

    func selectProcess(_ proc: ProcessItem) async {
        selectedProcess = proc
        do {
            let info = try? await client.getProcessInfo(pid: proc.pid)
            processInfo = info
            let maps = try await client.getProcessMaps(pid: proc.pid)
            sections = maps
            lastClickedSectionIndex = nil
            log("Attached to \(proc.displayName) — \(maps.count) memory sections (\(selectedSectionCount) RW selected).")
        } catch {
            log("Failed to load maps for \(proc.displayName): \(error.localizedDescription)")
        }
    }

    // MARK: - Scanning

    func startFirstScan() {
        guard let proc = selectedProcess, !isScanning else { return }
        if scanCompareType.needsPrimaryValue && scanPrimaryInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            log("Enter a scan value.")
            return
        }

        isScanning = true
        scanProgress = 0
        scanElapsedSeconds = 0
        scanStartTime = Date()
        scanResults = []
        startScanElapsedTimer()
        scanStatusText = "Starting First Scan..."

        let currentSections = sections
        let vType = scanValueType
        let cType = scanCompareType
        let pIn = scanPrimaryInput
        let sIn = scanSecondaryInput
        let hex = scanIsHex
        let align = scanAlignment
        let execMode = scanExecutionMode

        scanTask = Task {
            defer {
                isScanning = false
                stopScanElapsedTimer()
            }
            do {
                let results = try await scanner.firstScan(
                    client: client,
                    pid: proc.pid,
                    sections: currentSections,
                    valueType: vType,
                    compareType: cType,
                    primaryInput: pIn,
                    secondaryInput: sIn,
                    isHex: hex,
                    alignment: align,
                    executionMode: execMode,
                    onResultsBatch: { batch in
                        Task { @MainActor in
                            if self.scanResults.count < 5000 {
                                let remaining = 5000 - self.scanResults.count
                                self.scanResults.append(contentsOf: batch.prefix(remaining))
                            }
                        }
                    }
                ) { prog, status in
                    Task { @MainActor in
                        self.scanProgress = prog
                        self.scanStatusText = status
                    }
                }
                self.scanResults = results
                self.scanTotalHitCount = await scanner.lastTotalHitCount
                self.hasFirstScanned = true
                let elapsed = Date().timeIntervalSince(self.scanStartTime ?? Date())
                self.scanElapsedSeconds = elapsed
                if cType == .unknownInitialValue {
                    self.scanCompareType = .changedValue
                    self.scanStatusText = String(format: "Snapshot (%llu slots) saved in %.1fs. Run Next Scan.", self.scanTotalHitCount, elapsed)
                } else if self.scanTotalHitCount > UInt64(results.count) {
                    self.scanStatusText = String(format: "Found %llu results in %.1fs (showing %d).", self.scanTotalHitCount, elapsed, results.count)
                } else {
                    self.scanStatusText = String(format: "Found %d results in %.1fs.", results.count, elapsed)
                }
                self.log(String(format: "First Scan finished: %llu results in %.1fs.", max(self.scanTotalHitCount, UInt64(results.count)), elapsed))
            } catch is CancellationError {
                let elapsed = Date().timeIntervalSince(self.scanStartTime ?? Date())
                self.scanElapsedSeconds = elapsed
                if !self.scanResults.isEmpty {
                    self.hasFirstScanned = true
                }
                self.scanStatusText = String(format: "Cancelled at %.1fs (%d partial results).", elapsed, self.scanResults.count)
                self.log("Scan cancelled (\(self.scanResults.count) partial results kept).")
            } catch {
                self.scanStatusText = "Error: \(error.localizedDescription)"
                self.log("Scan error: \(error.localizedDescription)")
            }
        }
    }

    func startNextScan() {
        guard let proc = selectedProcess, !isScanning, hasFirstScanned else { return }

        isScanning = true
        scanProgress = 0
        scanElapsedSeconds = 0
        scanStartTime = Date()
        startScanElapsedTimer()
        scanStatusText = "Starting Next Scan..."

        let prev = scanResults
        let vType = scanValueType
        let cType = scanCompareType
        let pIn = scanPrimaryInput
        let sIn = scanSecondaryInput
        let hex = scanIsHex
        let align = scanAlignment

        scanTask = Task {
            defer {
                isScanning = false
                stopScanElapsedTimer()
            }
            do {
                let results = try await scanner.nextScan(
                    client: client,
                    pid: proc.pid,
                    previousResults: prev,
                    valueType: vType,
                    compareType: cType,
                    primaryInput: pIn,
                    secondaryInput: sIn,
                    isHex: hex,
                    alignment: align
                ) { prog, status in
                    Task { @MainActor in
                        self.scanProgress = prog
                        self.scanStatusText = status
                    }
                }
                self.scanResults = results
                self.scanTotalHitCount = await scanner.lastTotalHitCount
                let elapsed = Date().timeIntervalSince(self.scanStartTime ?? Date())
                self.scanElapsedSeconds = elapsed
                if self.scanTotalHitCount > UInt64(results.count) {
                    self.scanStatusText = String(format: "Found %llu results in %.1fs (showing %d).", self.scanTotalHitCount, elapsed, results.count)
                } else {
                    self.scanStatusText = String(format: "Found %d results in %.1fs.", results.count, elapsed)
                }
                self.log(String(format: "Next Scan finished: %llu results in %.1fs.", max(self.scanTotalHitCount, UInt64(results.count)), elapsed))
            } catch is CancellationError {
                self.scanStatusText = "Scan cancelled."
            } catch {
                self.scanStatusText = "Error: \(error.localizedDescription)"
                self.log("Next Scan error: \(error.localizedDescription)")
            }
        }
    }

    func resetScan() {
        scanTask?.cancel()
        stopScanElapsedTimer()
        isScanning = false
        hasFirstScanned = false
        scanResults = []
        scanTotalHitCount = 0
        selectedResultIDs = []
        scanProgress = 0
        scanElapsedSeconds = 0
        scanStatusText = "Ready"
        if !ScanCompareType.firstScanCases.contains(scanCompareType) {
            scanCompareType = .exactValue
        }
        Task { await scanner.clearSnapshots(client: client) }
    }

    private func startScanElapsedTimer() {
        scanElapsedTimer?.invalidate()
        scanElapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.scanStartTime, self.isScanning else { return }
                self.scanElapsedSeconds = Date().timeIntervalSince(start)
            }
        }
    }

    private func stopScanElapsedTimer() {
        scanElapsedTimer?.invalidate()
        scanElapsedTimer = nil
    }

    func cancelScan() {
        scanTask?.cancel()
        if let proc = selectedProcess, !turboScanSummary.isEmpty {
            let ip = ps4IP.trimmingCharacters(in: .whitespacesAndNewlines)
            Task.detached {
                PS4DebugClient.sendTurboCancel(ip: ip, port: 744, pid: proc.pid)
            }
        }
    }

    func refreshScanResults() {
        guard let proc = selectedProcess, !scanResults.isEmpty else { return }
        let current = scanResults
        Task {
            do {
                let updated = try await scanner.refreshResults(client: client, pid: proc.pid, results: current)
                self.scanResults = updated
            } catch {
                log("Refresh results error: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Cheat List & Freeze

    func addResultsToCheatList(_ results: [ScanResult]) {
        for r in results {
            if cheats.contains(where: { $0.address == r.address && !$0.isPointer }) { continue }
            cheats.append(CheatEntry(
                isLocked: false,
                description: "Cheat \(cheats.count + 1)",
                address: r.address,
                sectionName: r.sectionName,
                valueType: r.valueType,
                valueString: r.formattedValue,
                isHex: r.isHex
            ))
        }
        log("Added \(results.count) address(es) to Cheat List.")
    }

    func addPointerToCheatList(_ chain: PointerChain) {
        cheats.append(CheatEntry(
            isLocked: false,
            description: "Pointer \(cheats.count + 1)",
            address: chain.baseAddress,
            sectionName: chain.baseSectionName,
            valueType: scanValueType,
            valueString: "0",
            isHex: false,
            pointerOffsets: chain.offsets
        ))
        log("Added pointer chain to Cheat List.")
    }

    func writeCheat(_ entry: CheatEntry) {
        guard let proc = selectedProcess else { return }
        guard let bytes = ValueCodec.parseToBytes(entry.valueString, type: entry.valueType, isHex: entry.isHex) else {
            log("Invalid value '\(entry.valueString)' for \(entry.description)")
            return
        }
        Task {
            do {
                let targetAddr = try await resolveCheatAddress(entry, pid: proc.pid)
                try await client.writeMemory(pid: proc.pid, address: targetAddr, data: bytes)
            } catch {
                log("Write cheat error (\(entry.description)): \(error.localizedDescription)")
            }
        }
    }

    private func resolveCheatAddress(_ entry: CheatEntry, pid: Int32) async throws -> UInt64 {
        if entry.pointerOffsets.isEmpty {
            return entry.address
        }
        var currentAddr = entry.address
        for off in entry.pointerOffsets {
            let ptrData = try await client.readMemory(pid: pid, address: currentAddr, length: 8)
            let ptrVal = UInt64(littleEndian: ptrData.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
            currentAddr = UInt64(bitPattern: Int64(bitPattern: ptrVal) &+ off)
        }
        return currentAddr
    }

    private func startFreezeTimer() {
        freezeTimer?.invalidate()
        freezeTimer = Timer.scheduledTimer(withTimeInterval: freezeIntervalMs / 1000.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickFreeze()
            }
        }
    }

    func updateFreezeInterval() {
        startFreezeTimer()
    }

    private func tickFreeze() {
        guard isConnected, isFreezeActive, let proc = selectedProcess else { return }
        let locked = cheats.filter { $0.isLocked }
        guard !locked.isEmpty else { return }
        Task {
            for entry in locked {
                guard let bytes = ValueCodec.parseToBytes(entry.valueString, type: entry.valueType, isHex: entry.isHex) else { continue }
                if let addr = try? await resolveCheatAddress(entry, pid: proc.pid) {
                    try? await client.writeMemory(pid: proc.pid, address: addr, data: bytes)
                }
            }
        }
    }

    func saveCHTFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.init(filenameExtension: "cht")!]
        panel.nameFieldStringValue = "\(processInfo?.titleID ?? selectedProcess?.name ?? "cheats").cht"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let content = CHTFileCodec.exportCHT(
            processName: selectedProcess?.name ?? "eboot.bin",
            titleID: processInfo?.titleID ?? "",
            cheats: cheats
        )
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            log("Saved \(cheats.count) cheats to \(url.lastPathComponent)")
        } catch {
            log("Save .cht error: \(error.localizedDescription)")
        }
    }

    func openCHTFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "cht")!, .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            let loaded = CHTFileCodec.importCHT(content)
            cheats.append(contentsOf: loaded)
            log("Loaded \(loaded.count) cheats from \(url.lastPathComponent)")
        } catch {
            log("Open .cht error: \(error.localizedDescription)")
        }
    }

    // MARK: - Hex Editor

    func openInHexEditor(address: UInt64) {
        hexAddressInput = String(format: "%016llX", address)
        activeTab = .hex
        loadHexMemory()
    }

    func loadHexMemory() {
        guard let proc = selectedProcess, let addr = ValueCodec.parseAddress(hexAddressInput) else { return }
        let len = Int32(max(16, min(4096, hexLength)))
        Task {
            do {
                let data = try await client.readMemory(pid: proc.pid, address: addr, length: len)
                self.hexBaseAddress = addr
                self.hexOriginalData = data
                self.hexEditedBytes = [:]
                self.hexSearchMatchOffset = nil
                log("Loaded \(data.count) bytes at \(String(format: "%016llX", addr))")
            } catch {
                log("Hex read error: \(error.localizedDescription)")
            }
        }
    }

    func commitHexEdits() {
        guard let proc = selectedProcess, !hexEditedBytes.isEmpty else { return }
        var updated = hexOriginalData
        for (idx, byte) in hexEditedBytes where idx < updated.count {
            updated[idx] = byte
        }
        let base = hexBaseAddress
        let edits = hexEditedBytes
        Task {
            do {
                // Write contiguous or full block
                for (idx, byte) in edits where idx < updated.count {
                    try await client.writeMemory(pid: proc.pid, address: base + UInt64(idx), data: Data([byte]))
                }
                self.hexOriginalData = updated
                self.hexEditedBytes = [:]
                log("Wrote \(edits.count) modified byte(s) at \(String(format: "%016llX", base))")
            } catch {
                log("Hex write error: \(error.localizedDescription)")
            }
        }
    }

    func searchHexBuffer() {
        guard !hexOriginalData.isEmpty else { return }
        if let pattern = ValueCodec.parseAOBPattern(hexSearchInput) {
            let limit = hexOriginalData.count - pattern.count
            if limit >= 0 {
                for i in 0...limit {
                    var ok = true
                    for j in 0..<pattern.count {
                        if !pattern[j].isWildcard && hexOriginalData[i + j] != pattern[j].byte {
                            ok = false
                            break
                        }
                    }
                    if ok {
                        hexSearchMatchOffset = i
                        return
                    }
                }
            }
        } else if let ascii = hexSearchInput.data(using: .utf8), !ascii.isEmpty {
            if let range = hexOriginalData.range(of: ascii) {
                hexSearchMatchOffset = range.lowerBound
                return
            }
        }
        hexSearchMatchOffset = nil
    }

    // MARK: - Pointer Finder

    func openInPointerFinder(address: UInt64) {
        pointerTargetInput = String(format: "%016llX", address)
        activeTab = .pointer
    }

    func startPointerScan() {
        guard let proc = selectedProcess,
              let targetAddr = ValueCodec.parseAddress(pointerTargetInput),
              !isFindingPointers else { return }

        let maxOff = Int64(pointerMaxOffsetHex, radix: 16) ?? 0x1000
        let depth = pointerMaxDepth
        let currentSections = sections

        isFindingPointers = true
        pointerProgress = 0
        pointerStatusText = "Scanning pointers..."

        pointerTask = Task {
            defer { isFindingPointers = false }
            do {
                let chains = try await scanner.findPointers(
                    client: client,
                    pid: proc.pid,
                    sections: currentSections,
                    targetAddress: targetAddr,
                    maxOffset: maxOff,
                    maxDepth: depth
                ) { prog, status in
                    Task { @MainActor in
                        self.pointerProgress = prog
                        self.pointerStatusText = status
                    }
                }
                self.pointerChains = chains
                self.pointerStatusText = "Found \(chains.count) pointer chain(s)."
                log("Pointer scan finished: \(chains.count) chains.")
            } catch is CancellationError {
                self.pointerStatusText = "Pointer scan cancelled."
            } catch {
                self.pointerStatusText = "Error: \(error.localizedDescription)"
            }
        }
    }

    func cancelPointerScan() {
        pointerTask?.cancel()
    }
}
