import Foundation

actor MemoryScanner {
    struct UnknownSnapshot {
        let sectionIndex: Int
        let sectionName: String
        let startAddress: UInt64
        var data: Data
    }

    private struct SectionSlice: Sendable {
        let sectionIndex: Int
        let sectionName: String
        let startAddress: UInt64
        let validByteCount: Int
        let readLength: Int
    }

    private struct ReadGroupJob: Sendable {
        let baseAddress: UInt64
        let totalReadLength: Int32
        let slices: [SectionSlice]
        let totalValidBytes: UInt64
    }

    private actor JobQueue {
        private var jobs: [ReadGroupJob]
        private var index = 0
        let totalBytes: UInt64
        var completedBytes: UInt64 = 0
        var totalHits: Int = 0

        init(jobs: [ReadGroupJob], totalBytes: UInt64) {
            self.jobs = jobs
            self.totalBytes = totalBytes
        }

        func next() -> ReadGroupJob? {
            guard index < jobs.count else { return nil }
            let j = jobs[index]
            index += 1
            return j
        }

        func record(bytes: UInt64, hits: Int) -> (Double, Int) {
            completedBytes += bytes
            totalHits += hits
            let frac = Double(completedBytes) / Double(max(1, totalBytes))
            return (min(1.0, frac), totalHits)
        }
    }

    private final class WorkerBox: @unchecked Sendable {
        private let lock = NSLock()
        private var workers: [PS4DebugClient] = []

        func set(_ list: [PS4DebugClient]) {
            lock.lock()
            workers = list
            lock.unlock()
        }

        func abortAll() {
            lock.lock()
            let copy = workers
            lock.unlock()
            for w in copy {
                w.forceAbort()
            }
        }
    }

    private var unknownSnapshots: [UnknownSnapshot] = []
    private(set) var isUnknownScanActive: Bool = false

    private(set) var isTurboSessionActive: Bool = false
    private var turboWorkers: [PS4DebugClient] = []
    private var turboWorkerDedicated: [Bool] = []
    private var turboWorkerCounts: [UInt64] = []
    private var turboSections: [MemorySection] = []
    private var turboValueLength: Int = 4
    private(set) var lastTotalHitCount: UInt64 = 0

    func clearSnapshots(client: PS4DebugClient? = nil) async {
        unknownSnapshots.removeAll()
        isUnknownScanActive = false
        await endTurboWorkers(primaryClient: client)
        turboSections.removeAll()
        lastTotalHitCount = 0
    }

    private func endTurboWorkers(primaryClient: PS4DebugClient?) async {
        if !turboWorkers.isEmpty {
            for idx in turboWorkers.indices {
                let w = turboWorkers[idx]
                await w.turboScanEnd()
                if idx < turboWorkerDedicated.count && turboWorkerDedicated[idx] {
                    await w.disconnect()
                }
            }
            turboWorkers.removeAll()
            turboWorkerDedicated.removeAll()
            turboWorkerCounts.removeAll()
        } else if isTurboSessionActive {
            await primaryClient?.turboScanEnd()
        }
        isTurboSessionActive = false
    }

    // MARK: - First Scan

    func firstScan(
        client: PS4DebugClient,
        pid: Int32,
        sections: [MemorySection],
        valueType: ScanValueType,
        compareType: ScanCompareType,
        primaryInput: String,
        secondaryInput: String,
        isHex: Bool,
        alignment: Int,
        executionMode: ScanExecutionMode = .auto,
        maxResults: Int = 200_000,
        displayLimit: Int = 5_000,
        onResultsBatch: @Sendable @escaping ([ScanResult]) -> Void = { _ in },
        progress: @Sendable @escaping (Double, String) -> Void
    ) async throws -> [ScanResult] {
        await clearSnapshots(client: client)

        let selected = sections
            .filter { $0.isSelected && $0.length > 0 && $0.isReadable }
            .sorted { $0.start < $1.start }
        guard !selected.isEmpty else { return [] }

        let aobPattern: [(byte: UInt8, isWildcard: Bool)]? =
            (valueType == .byteArray) ? ValueCodec.parseAOBPattern(primaryInput) : nil
        let hasWildcards = aobPattern?.contains(where: { $0.isWildcard }) ?? false

        let primaryBytes: Data?
        let aobMask: Data?
        if compareType == .unknownInitialValue {
            primaryBytes = nil
            aobMask = nil
        } else if valueType == .byteArray {
            guard let pat = aobPattern else { return [] }
            primaryBytes = Data(pat.map { $0.byte })
            aobMask = Data(pat.map { $0.isWildcard ? UInt8(0) : UInt8(1) })
        } else {
            primaryBytes = ValueCodec.parseToBytes(primaryInput, type: valueType, isHex: isHex)
            guard primaryBytes != nil else { return [] }
            aobMask = nil
        }

        let secondaryBytes: Data? = compareType.needsSecondaryValue
            ? ValueCodec.parseToBytes(secondaryInput, type: valueType, isHex: isHex)
            : nil
        if compareType.needsSecondaryValue && secondaryBytes == nil {
            return []
        }

        let totalBytes = selected.reduce(UInt64(0)) { $0 + $1.length }

        // TurboScan Fast Path (multi-connection parallel AVX2 SIMD + physical-page aliasing on console)
        if executionMode == .auto,
           let caps = await client.turboCaps,
           caps.supportsResidentSegments,
           (compareType != .unknownInitialValue || caps.supportsSnapshot) {
            var segments: [TurboScanSegment] = []
            segments.reserveCapacity(selected.count)
            let maxSegLen: UInt64 = 0x20000000 // 512 MB cap per u32 segment
            for sec in selected {
                var off: UInt64 = 0
                while off < sec.length {
                    let len = UInt32(min(maxSegLen, sec.length - off))
                    segments.append(TurboScanSegment(address: sec.start + off, length: len))
                    off += UInt64(len)
                }
            }

            let elemLen = valueType == .byteArray ? (primaryBytes?.count ?? 1) :
                          valueType == .string ? (primaryBytes?.count ?? 1) :
                          valueType.byteSize
            let totalMB = totalBytes / (1024 * 1024)

            if compareType == .unknownInitialValue {
                var flags: UInt32 = 0x04 | 0x10 | 0x40 // TS_SNAPSHOT | TS_SNAPSHOT_SEGMENTS | TS_SNAPSHOT_KEEP_PREVIOUS
                if caps.supportsAliasing { flags |= 0x01 }
                progress(0.05, "TurboScan snapshot (\(totalMB) MB)...")
                if let snapRes = try? await client.turboScanStartSnapshot(
                    pid: pid,
                    segments: segments,
                    valueType: valueType,
                    alignment: UInt8(clamping: alignment),
                    flags: flags,
                    progress: progress
                ), snapRes.ok {
                    isTurboSessionActive = true
                    turboWorkers = [client]
                    turboWorkerDedicated = [false]
                    turboWorkerCounts = [snapRes.count]
                    turboSections = selected
                    turboValueLength = max(1, elemLen)
                    lastTotalHitCount = snapRes.count
                    progress(1.0, "Snapshot ready (\(snapRes.count) slots). Run Next Scan.")
                    return []
                }
            } else if let pBytes = primaryBytes {
                var mutFlags: UInt32 = 0x02 | 0x10 // TS_SERVER_RESIDENT | TS_SNAPSHOT_SEGMENTS
                if caps.supportsAliasing { mutFlags |= 0x01 }
                if caps.supportsFloatPolicy && (valueType == .float || valueType == .double) {
                    mutFlags |= 0x400 // TS_FLOAT_EXACT
                }
                let scanFlags = mutFlags

                // Spin up min(maxThreads, 4) parallel TurboScan workers balanced by byte count
                let desiredWorkers = max(1, min(4, min(Int(caps.maxThreads), segments.count)))
                let host = await client.connectedHost
                let port = await client.connectedPort

                var activeWorkers: [PS4DebugClient] = [client]
                var dedicatedFlags: [Bool] = [false]
                if desiredWorkers > 1 && !host.isEmpty {
                    for _ in 1..<desiredWorkers {
                        let w = PS4DebugClient()
                        if (try? await w.connect(ip: host, port: port)) != nil {
                            await w.setInheritedTurboAuth(caps: caps)
                            activeWorkers.append(w)
                            dedicatedFlags.append(true)
                        }
                    }
                }

                let n = activeWorkers.count
                var buckets = [[TurboScanSegment]](repeating: [], count: n)
                var bucketBytes = [UInt64](repeating: 0, count: n)
                for seg in segments.sorted(by: { $0.length > $1.length }) {
                    var minIdx = 0
                    for k in 1..<n where bucketBytes[k] < bucketBytes[minIdx] {
                        minIdx = k
                    }
                    buckets[minIdx].append(seg)
                    bucketBytes[minIdx] += UInt64(seg.length)
                }

                progress(0.25, "TurboScan \(n)x across \(totalMB) MB...")
                let workerBox = WorkerBox()
                let dedicatedWorkersOnly = zip(activeWorkers, dedicatedFlags).compactMap { $1 ? $0 : nil }
                workerBox.set(dedicatedWorkersOnly)

                let alignU8 = UInt8(clamping: alignment)
                var workerResults = [(stored: Bool, count: UInt64)](repeating: (false, 0), count: n)
                var scanFailed = false

                do {
                    try await withTaskCancellationHandler {
                        try await withThrowingTaskGroup(of: (Int, Bool, UInt64).self) { group in
                            for idx in 0..<n {
                                let w = activeWorkers[idx]
                                let bSegs = buckets[idx]
                                group.addTask {
                                    if bSegs.isEmpty {
                                        return (idx, true, 0)
                                    }
                                    let r = try await w.turboScanStartKnown(
                                        pid: pid,
                                        segments: bSegs,
                                        valueType: valueType,
                                        compareType: compareType,
                                        alignment: alignU8,
                                        valueBytes: pBytes,
                                        extraValueBytes: secondaryBytes,
                                        aobMask: aobMask,
                                        flags: scanFlags
                                    )
                                    return (idx, r.stored, r.count)
                                }
                            }
                            for try await (idx, stored, cnt) in group {
                                workerResults[idx] = (stored, cnt)
                            }
                        }
                    } onCancel: {
                        workerBox.abortAll()
                    }
                } catch {
                    scanFailed = true
                }

                let allStored = !scanFailed && workerResults.allSatisfy { $0.stored }
                if allStored {
                    try Task.checkCancellation()
                    let counts = workerResults.map { $0.count }
                    let totalFound = counts.reduce(UInt64(0), +)

                    isTurboSessionActive = true
                    turboWorkers = activeWorkers
                    turboWorkerDedicated = dedicatedFlags
                    turboWorkerCounts = counts
                    turboSections = selected
                    turboValueLength = max(1, elemLen)
                    lastTotalHitCount = totalFound

                    var mapped: [ScanResult] = []
                    if totalFound > 0 {
                        progress(0.85, "Fetching results...")
                        var remainingBudget = UInt64(displayLimit)
                        for idx in 0..<n where counts[idx] > 0 && remainingBudget > 0 {
                            let want = UInt32(min(remainingBudget, counts[idx]))
                            let recs = try await activeWorkers[idx].turboScanGet(
                                startIndex: 0,
                                count: want,
                                valueLength: turboValueLength
                            )
                            for rec in recs {
                                let sec = Self.findSection(for: rec.address, in: selected)
                                mapped.append(ScanResult(
                                    address: rec.address,
                                    sectionIndex: sec?.index ?? 0,
                                    sectionName: sec?.name ?? "",
                                    valueBytes: rec.currentBytes,
                                    previousBytes: rec.previousBytes,
                                    valueType: valueType,
                                    isHex: isHex
                                ))
                            }
                            remainingBudget -= UInt64(recs.count)
                        }
                        mapped.sort { $0.address < $1.address }
                    }
                    progress(1.0, "TurboScan complete: \(totalFound) results")
                    return mapped
                }

                // Clean up Turbo workers if declined/failed before fallback
                for idx in activeWorkers.indices {
                    await activeWorkers[idx].turboScanEnd()
                    if dedicatedFlags[idx] {
                        await activeWorkers[idx].disconnect()
                    }
                }
                try Task.checkCancellation()
            }
        }

        let largeChunkSize = 4 * 1024 * 1024

        let wantsConsoleScan = (executionMode == .console)
        let canUseConsoleScan = wantsConsoleScan &&
            (compareType != .unknownInitialValue) &&
            !hasWildcards &&
            (primaryBytes != nil)

        if canUseConsoleScan, let pBytes = primaryBytes {
            let totalMB = totalBytes / (1024 * 1024)
            progress(0.2, "Scanning \(totalMB) MB on console...")
            if let rawAddresses = try? await client.scanProcess(
                pid: pid,
                valueType: valueType,
                compareType: compareType,
                valueBytes: pBytes,
                extraValueBytes: secondaryBytes
            ) {
                try Task.checkCancellation()
                progress(0.8, "Filtering \(rawAddresses.count) hits against selected sections...")
                let step = UInt64(max(1, alignment))
                var results: [ScanResult] = []
                results.reserveCapacity(min(rawAddresses.count, maxResults))

                let valueByteCount = valueType == .byteArray ? pBytes.count :
                                     valueType == .string ? pBytes.count :
                                     valueType.byteSize

                for addr in rawAddresses {
                    if step > 1 && (addr % step) != 0 { continue }
                    if let sec = Self.findSection(for: addr, in: selected) {
                        results.append(ScanResult(
                            address: addr,
                            sectionIndex: sec.index,
                            sectionName: sec.name,
                            valueBytes: pBytes,
                            previousBytes: pBytes,
                            valueType: valueType,
                            isHex: isHex
                        ))
                        if results.count >= maxResults { break }
                    }
                }

                if compareType != .exactValue && !results.isEmpty {
                    progress(0.9, "Reading matched values...")
                    let refreshLimit = min(results.count, 5000)
                    let refreshed = try await refreshResults(
                        client: client,
                        pid: pid,
                        results: Array(results.prefix(refreshLimit)),
                        limit: refreshLimit,
                        byteSizeOverride: valueByteCount
                    )
                    if results.count > refreshLimit {
                        results.replaceSubrange(0..<refreshLimit, with: refreshed)
                    } else {
                        results = refreshed
                    }
                }

                lastTotalHitCount = UInt64(results.count)
                progress(1.0, "Scan complete: \(results.count) results")
                return results
            }
        }

        if compareType == .unknownInitialValue {
            isUnknownScanActive = true
            var snapshots: [UnknownSnapshot] = []
            var scannedBytes: UInt64 = 0
            for sec in selected {
                try Task.checkCancellation()
                var secData = Data()
                secData.reserveCapacity(Int(min(sec.length, 64 * 1024 * 1024)))
                var offset: UInt64 = 0
                while offset < sec.length {
                    try Task.checkCancellation()
                    let toRead = Int32(min(UInt64(largeChunkSize), sec.length - offset))
                    if let chunk = try? await client.readMemory(pid: pid, address: sec.start + offset, length: toRead) {
                        secData.append(chunk)
                    } else {
                        secData.append(Data(count: Int(toRead)))
                    }
                    offset += UInt64(toRead)
                    scannedBytes += UInt64(toRead)
                    progress(Double(scannedBytes) / Double(max(1, totalBytes)), "Snapshotting \(sec.name)...")
                }
                snapshots.append(UnknownSnapshot(
                    sectionIndex: sec.index,
                    sectionName: sec.name,
                    startAddress: sec.start,
                    data: secData
                ))
            }
            self.unknownSnapshots = snapshots
            return []
        }

        let elemSize = valueType == .byteArray ? (aobPattern?.count ?? 1) :
                       valueType == .string ? (primaryBytes?.count ?? 1) :
                       valueType.byteSize
        let step = max(1, alignment)
        let overlap = max(0, elemSize - 1)

        var rawSlices: [SectionSlice] = []
        for sec in selected {
            var offset: UInt64 = 0
            while offset < sec.length {
                let remaining = sec.length - offset
                let baseLen = Int(min(UInt64(largeChunkSize), remaining))
                let extra = Int(min(UInt64(overlap), remaining - UInt64(baseLen)))
                rawSlices.append(SectionSlice(
                    sectionIndex: sec.index,
                    sectionName: sec.name,
                    startAddress: sec.start + offset,
                    validByteCount: baseLen,
                    readLength: baseLen + extra
                ))
                offset += UInt64(baseLen)
            }
        }

        let maxMergeSpan: UInt64 = 8 * 1024 * 1024
        let maxMergeGap: UInt64 = 256 * 1024

        var jobs: [ReadGroupJob] = []
        var curSlices: [SectionSlice] = []
        var groupStart: UInt64 = 0
        var groupEnd: UInt64 = 0
        var groupValid: UInt64 = 0

        for slice in rawSlices {
            let sStart = slice.startAddress
            let sEnd = sStart + UInt64(slice.readLength)
            if curSlices.isEmpty {
                curSlices = [slice]
                groupStart = sStart
                groupEnd = sEnd
                groupValid = UInt64(slice.validByteCount)
            } else if sStart >= groupEnd && (sStart - groupEnd) <= maxMergeGap && (sEnd - groupStart) <= maxMergeSpan {
                curSlices.append(slice)
                groupEnd = max(groupEnd, sEnd)
                groupValid += UInt64(slice.validByteCount)
            } else {
                jobs.append(ReadGroupJob(
                    baseAddress: groupStart,
                    totalReadLength: Int32(groupEnd - groupStart),
                    slices: curSlices,
                    totalValidBytes: groupValid
                ))
                curSlices = [slice]
                groupStart = sStart
                groupEnd = sEnd
                groupValid = UInt64(slice.validByteCount)
            }
        }
        if !curSlices.isEmpty {
            jobs.append(ReadGroupJob(
                baseAddress: groupStart,
                totalReadLength: Int32(groupEnd - groupStart),
                slices: curSlices,
                totalValidBytes: groupValid
            ))
        }

        let host = await client.connectedHost
        let port = await client.connectedPort
        let workerCount = host.isEmpty ? 1 : min(3, max(1, jobs.count))

        var workers: [PS4DebugClient] = []
        if workerCount > 1 {
            for _ in 0..<workerCount {
                let w = PS4DebugClient()
                if (try? await w.connect(ip: host, port: port)) != nil {
                    workers.append(w)
                }
            }
        }
        let usedDedicatedWorkers = !workers.isEmpty
        if workers.isEmpty {
            workers = [client]
        }

        let workerBox = WorkerBox()
        if usedDedicatedWorkers {
            workerBox.set(workers)
        }

        let queue = JobQueue(jobs: jobs, totalBytes: totalBytes)
        var allResults: [ScanResult] = []

        do {
            try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: [ScanResult].self) { group in
                    for worker in workers {
                        group.addTask {
                            var localResults: [ScanResult] = []
                            while let job = await queue.next() {
                                try Task.checkCancellation()

                                var groupHits: [ScanResult] = []
                                if let block = try? await worker.readMemory(
                                    pid: pid,
                                    address: job.baseAddress,
                                    length: job.totalReadLength
                                ) {
                                    for slice in job.slices {
                                        let rel = Int(slice.startAddress - job.baseAddress)
                                        let avail = min(slice.readLength, block.count - rel)
                                        let maxStart = min(slice.validByteCount - 1, avail - elemSize)
                                        if rel >= 0 && maxStart >= 0 {
                                            Self.scanBuffer(
                                                data: block,
                                                baseOffset: rel,
                                                maxStart: maxStart,
                                                slice: slice,
                                                elemSize: elemSize,
                                                step: step,
                                                valueType: valueType,
                                                compareType: compareType,
                                                primary: primaryBytes,
                                                secondary: secondaryBytes,
                                                aobPattern: aobPattern,
                                                isHex: isHex,
                                                out: &groupHits
                                            )
                                        }
                                    }
                                } else if job.slices.count > 1 {
                                    for slice in job.slices {
                                        try Task.checkCancellation()
                                        guard let sData = try? await worker.readMemory(
                                            pid: pid,
                                            address: slice.startAddress,
                                            length: Int32(slice.readLength)
                                        ) else { continue }
                                        let maxStart = min(slice.validByteCount - 1, sData.count - elemSize)
                                        if maxStart >= 0 {
                                            Self.scanBuffer(
                                                data: sData,
                                                baseOffset: 0,
                                                maxStart: maxStart,
                                                slice: slice,
                                                elemSize: elemSize,
                                                step: step,
                                                valueType: valueType,
                                                compareType: compareType,
                                                primary: primaryBytes,
                                                secondary: secondaryBytes,
                                                aobPattern: aobPattern,
                                                isHex: isHex,
                                                out: &groupHits
                                            )
                                        }
                                    }
                                }

                                if !groupHits.isEmpty {
                                    localResults.append(contentsOf: groupHits)
                                    onResultsBatch(groupHits)
                                }

                                let lastName = job.slices.last?.sectionName ?? ""
                                let (frac, hits) = await queue.record(bytes: job.totalValidBytes, hits: groupHits.count)
                                progress(frac, "Scanning \(lastName) (\(hits) found)...")
                                if hits >= maxResults {
                                    break
                                }
                            }
                            return localResults
                        }
                    }

                    for try await part in group {
                        allResults.append(contentsOf: part)
                        if allResults.count >= maxResults {
                            group.cancelAll()
                            break
                        }
                    }
                }
            } onCancel: {
                workerBox.abortAll()
            }
        } catch {
            if usedDedicatedWorkers {
                for w in workers { await w.disconnect() }
            }
            throw error
        }

        if usedDedicatedWorkers {
            for w in workers { await w.disconnect() }
        }

        if allResults.count > maxResults {
            allResults = Array(allResults.prefix(maxResults))
        }
        allResults.sort { $0.address < $1.address }
        lastTotalHitCount = UInt64(allResults.count)
        progress(1.0, "Scan complete: \(allResults.count) results")
        return allResults
    }

    // MARK: - Next Scan

    func nextScan(
        client: PS4DebugClient,
        pid: Int32,
        previousResults: [ScanResult],
        valueType: ScanValueType,
        compareType: ScanCompareType,
        primaryInput: String,
        secondaryInput: String,
        isHex: Bool,
        alignment: Int,
        maxResults: Int = 200_000,
        displayLimit: Int = 5_000,
        progress: @Sendable @escaping (Double, String) -> Void
    ) async throws -> [ScanResult] {
        let aobPattern: [(byte: UInt8, isWildcard: Bool)]? =
            (valueType == .byteArray) ? ValueCodec.parseAOBPattern(primaryInput) : nil

        let primaryBytes: Data?
        let aobMask: Data?
        if compareType.needsPrimaryValue {
            if valueType == .byteArray {
                guard let pat = aobPattern else { return previousResults }
                primaryBytes = Data(pat.map { $0.byte })
                aobMask = Data(pat.map { $0.isWildcard ? UInt8(0) : UInt8(1) })
            } else {
                primaryBytes = ValueCodec.parseToBytes(primaryInput, type: valueType, isHex: isHex)
                guard primaryBytes != nil else { return previousResults }
                aobMask = nil
            }
        } else {
            primaryBytes = nil
            aobMask = nil
        }

        let secondaryBytes: Data? = compareType.needsSecondaryValue
            ? ValueCodec.parseToBytes(secondaryInput, type: valueType, isHex: isHex)
            : nil
        if compareType.needsSecondaryValue && secondaryBytes == nil {
            return previousResults
        }

        // TurboScan parallel server-resident Next Scan
        if isTurboSessionActive, !turboWorkers.isEmpty, let caps = await client.turboCaps {
            var mutFlags: UInt32 = 0x02 // TS_SERVER_RESIDENT
            if caps.supportsRescanAliasing && turboWorkers.count == 1 {
                mutFlags |= 0x100 // TS_RESCAN_ALIASING is single-connection per PROTOCOL.md
            }
            if caps.supportsFloatPolicy && (valueType == .float || valueType == .double) {
                mutFlags |= 0x400
            }
            let scanFlags = mutFlags

            let declaredLenData: UInt32
            if let p = primaryBytes {
                declaredLenData = UInt32(p.count + (secondaryBytes?.count ?? 0))
            } else {
                declaredLenData = UInt32(turboValueLength)
            }

            progress(0.25, "Filtering on console (TurboScan)...")
            let workers = turboWorkers
            let oldCounts = turboWorkerCounts
            var newCounts = [UInt64](repeating: 0, count: workers.count)

            try await withThrowingTaskGroup(of: (Int, UInt64).self) { group in
                for idx in workers.indices {
                    if idx < oldCounts.count && oldCounts[idx] == 0 {
                        continue
                    }
                    let w = workers[idx]
                    group.addTask {
                        let cnt = try await w.turboScanCount(
                            pid: pid,
                            valueType: valueType,
                            compareType: compareType,
                            valueBytes: primaryBytes,
                            extraValueBytes: secondaryBytes,
                            aobMask: aobMask,
                            declaredLenData: declaredLenData,
                            flags: scanFlags,
                            progress: progress
                        )
                        return (idx, cnt)
                    }
                }
                for try await (idx, cnt) in group {
                    newCounts[idx] = cnt
                }
            }

            try Task.checkCancellation()
            turboWorkerCounts = newCounts
            let totalNew = newCounts.reduce(UInt64(0), +)
            lastTotalHitCount = totalNew

            var mapped: [ScanResult] = []
            if totalNew > 0 {
                progress(0.85, "Fetching results...")
                var remainingBudget = UInt64(displayLimit)
                for idx in workers.indices where newCounts[idx] > 0 && remainingBudget > 0 {
                    let want = UInt32(min(remainingBudget, newCounts[idx]))
                    let recs = try await workers[idx].turboScanGet(
                        startIndex: 0,
                        count: want,
                        valueLength: turboValueLength
                    )
                    for rec in recs {
                        let sec = Self.findSection(for: rec.address, in: turboSections)
                        mapped.append(ScanResult(
                            address: rec.address,
                            sectionIndex: sec?.index ?? 0,
                            sectionName: sec?.name ?? "",
                            valueBytes: rec.currentBytes,
                            previousBytes: rec.previousBytes,
                            valueType: valueType,
                            isHex: isHex
                        ))
                    }
                    remainingBudget -= UInt64(recs.count)
                }
                mapped.sort { $0.address < $1.address }
            }
            progress(1.0, "Next scan complete: \(totalNew) results")
            return mapped
        }

        if isUnknownScanActive && !unknownSnapshots.isEmpty {
            let elemSize = max(1, valueType.byteSize)
            let step = max(1, alignment)
            var results: [ScanResult] = []
            let totalBytes = unknownSnapshots.reduce(0) { $0 + $1.data.count }
            var processed = 0
            let chunkSize = 4 * 1024 * 1024

            for snap in unknownSnapshots {
                try Task.checkCancellation()
                var offset = 0
                while offset + elemSize <= snap.data.count {
                    try Task.checkCancellation()
                    let toRead = min(chunkSize, snap.data.count - offset)
                    let addr = snap.startAddress + UInt64(offset)
                    guard let newChunk = try? await client.readMemory(pid: pid, address: addr, length: Int32(toRead)) else {
                        offset += toRead
                        processed += toRead
                        continue
                    }

                    let limit = min(newChunk.count, snap.data.count - offset) - elemSize
                    if limit >= 0 {
                        newChunk.withUnsafeBytes { newRaw in
                            snap.data.withUnsafeBytes { oldRaw in
                                guard let newBase = newRaw.baseAddress,
                                      let oldBase = oldRaw.baseAddress else { return }
                                var i = 0
                                while i <= limit {
                                    let curPtr = newBase.advanced(by: i)
                                    let prevPtr = oldBase.advanced(by: offset + i)
                                    if Self.matchesPtr(
                                        candidate: curPtr,
                                        candidateLen: elemSize,
                                        previous: prevPtr,
                                        valueType: valueType,
                                        compareType: compareType,
                                        primary: primaryBytes,
                                        secondary: secondaryBytes,
                                        aobPattern: aobPattern
                                    ) {
                                        results.append(ScanResult(
                                            address: addr + UInt64(i),
                                            sectionIndex: snap.sectionIndex,
                                            sectionName: snap.sectionName,
                                            valueBytes: Data(bytes: curPtr, count: elemSize),
                                            previousBytes: Data(bytes: prevPtr, count: elemSize),
                                            valueType: valueType,
                                            isHex: isHex
                                        ))
                                        if results.count >= maxResults { return }
                                    }
                                    i += step
                                }
                            }
                        }
                        if results.count >= maxResults {
                            await clearSnapshots(client: client)
                            lastTotalHitCount = UInt64(results.count)
                            return results
                        }
                    }

                    offset += toRead
                    processed += toRead
                    progress(Double(processed) / Double(max(1, totalBytes)), "Filtering \(snap.sectionName)...")
                }
            }
            await clearSnapshots(client: client)
            lastTotalHitCount = UInt64(results.count)
            progress(1.0, "Next scan complete: \(results.count) results")
            return results
        }

        let sorted = previousResults.sorted { $0.address < $1.address }
        guard !sorted.isEmpty else { return [] }

        var filtered: [ScanResult] = []
        var idx = 0
        let total = sorted.count

        while idx < total {
            try Task.checkCancellation()
            let startAddr = sorted[idx].address
            var endIdx = idx
            var clusterEnd = startAddr + UInt64(max(1, sorted[idx].valueBytes.count))

            while endIdx + 1 < total {
                let nextItem = sorted[endIdx + 1]
                let nextEnd = nextItem.address + UInt64(max(1, nextItem.valueBytes.count))
                if nextItem.address - clusterEnd <= 16384 && (nextEnd - startAddr) <= 512 * 1024 {
                    endIdx += 1
                    clusterEnd = max(clusterEnd, nextEnd)
                } else {
                    break
                }
            }

            let readLen = Int32(clusterEnd - startAddr)
            if let block = try? await client.readMemory(pid: pid, address: startAddr, length: readLen) {
                block.withUnsafeBytes { rawBuf in
                    guard let basePtr = rawBuf.baseAddress else { return }
                    for j in idx...endIdx {
                        let item = sorted[j]
                        let rel = Int(item.address - startAddr)
                        let size = max(1, item.valueBytes.count)
                        guard rel >= 0 && rel + size <= block.count else { continue }
                        let curPtr = basePtr.advanced(by: rel)
                        let matched = item.valueBytes.withUnsafeBytes { prevBuf in
                            Self.matchesPtr(
                                candidate: curPtr,
                                candidateLen: size,
                                previous: prevBuf.baseAddress,
                                valueType: valueType,
                                compareType: compareType,
                                primary: primaryBytes,
                                secondary: secondaryBytes,
                                aobPattern: aobPattern
                            )
                        }
                        if matched {
                            var updated = item
                            updated.previousBytes = item.valueBytes
                            updated.valueBytes = Data(bytes: curPtr, count: size)
                            updated.isHex = isHex
                            filtered.append(updated)
                        }
                    }
                }
            }

            idx = endIdx + 1
            progress(Double(idx) / Double(total), "Filtering \(idx)/\(total)...")
        }

        lastTotalHitCount = UInt64(filtered.count)
        progress(1.0, "Next scan complete: \(filtered.count) results")
        return filtered
    }

    // MARK: - Refresh Results

    func refreshResults(
        client: PS4DebugClient,
        pid: Int32,
        results: [ScanResult],
        limit: Int = 500,
        byteSizeOverride: Int? = nil
    ) async throws -> [ScanResult] {
        let slice = Array(results.prefix(limit))
        let sorted = slice.sorted { $0.address < $1.address }
        var updatedMap: [UInt64: Data] = [:]

        var idx = 0
        while idx < sorted.count {
            let startAddr = sorted[idx].address
            var endIdx = idx
            let firstSize = byteSizeOverride ?? max(1, sorted[idx].valueBytes.count)
            var clusterEnd = startAddr + UInt64(firstSize)

            while endIdx + 1 < sorted.count {
                let nextItem = sorted[endIdx + 1]
                let itemSize = byteSizeOverride ?? max(1, nextItem.valueBytes.count)
                let nextEnd = nextItem.address + UInt64(itemSize)
                if nextItem.address - clusterEnd <= 16384 && (nextEnd - startAddr) <= 512 * 1024 {
                    endIdx += 1
                    clusterEnd = max(clusterEnd, nextEnd)
                } else {
                    break
                }
            }

            let readLen = Int32(clusterEnd - startAddr)
            if let block = try? await client.readMemory(pid: pid, address: startAddr, length: readLen) {
                for j in idx...endIdx {
                    let item = sorted[j]
                    let rel = Int(item.address - startAddr)
                    let size = byteSizeOverride ?? max(1, item.valueBytes.count)
                    if rel >= 0 && rel + size <= block.count {
                        updatedMap[item.address] = Data(block[rel..<(rel + size)])
                    }
                }
            }
            idx = endIdx + 1
        }

        return results.map { item in
            if let newBytes = updatedMap[item.address] {
                var copy = item
                copy.previousBytes = item.valueBytes
                copy.valueBytes = newBytes
                return copy
            }
            return item
        }
    }

    // MARK: - Pointer Finder

    func findPointers(
        client: PS4DebugClient,
        pid: Int32,
        sections: [MemorySection],
        targetAddress: UInt64,
        maxOffset: Int64,
        maxDepth: Int,
        maxResults: Int = 2000,
        progress: @Sendable (Double, String) -> Void
    ) async throws -> [PointerChain] {
        let rwSections = sections.filter { $0.isSelected && $0.isReadable && $0.length >= 8 }
        guard !rwSections.isEmpty else { return [] }

        struct Region {
            let name: String
            let start: UInt64
            let end: UInt64
            let data: Data
        }

        var regions: [Region] = []
        let totalBytes = rwSections.reduce(UInt64(0)) { $0 + $1.length }
        var readBytes: UInt64 = 0
        let chunkSize = 4 * 1024 * 1024

        for sec in rwSections {
            try Task.checkCancellation()
            var secData = Data()
            secData.reserveCapacity(Int(min(sec.length, 64 * 1024 * 1024)))
            var off: UInt64 = 0
            while off < sec.length {
                try Task.checkCancellation()
                let toRead = Int32(min(UInt64(chunkSize), sec.length - off))
                if let chunk = try? await client.readMemory(pid: pid, address: sec.start + off, length: toRead) {
                    secData.append(chunk)
                } else {
                    secData.append(Data(count: Int(toRead)))
                }
                off += UInt64(toRead)
                readBytes += UInt64(toRead)
                progress(0.5 * Double(readBytes) / Double(max(1, totalBytes)), "Reading \(sec.name)...")
            }
            regions.append(Region(name: sec.name, start: sec.start, end: sec.end, data: secData))
        }

        struct Node {
            let addr: UInt64
            let offsets: [Int64]
        }

        var frontier: [Node] = [Node(addr: targetAddress, offsets: [])]
        var found: [PointerChain] = []

        for depth in 1...max(1, min(3, maxDepth)) {
            try Task.checkCancellation()
            var nextFrontier: [Node] = []
            for (rIdx, reg) in regions.enumerated() {
                try Task.checkCancellation()
                let count = reg.data.count / 8
                reg.data.withUnsafeBytes { rawBuf in
                    let ptrs = rawBuf.bindMemory(to: UInt64.self)
                    for i in 0..<count {
                        let val = UInt64(littleEndian: ptrs[i])
                        if val < 0x10000 { continue }
                        for node in frontier {
                            let diff = Int64(bitPattern: node.addr &- val)
                            if diff >= 0 && diff <= maxOffset {
                                let ptrAddr = reg.start + UInt64(i * 8)
                                let newOffsets = [diff] + node.offsets
                                found.append(PointerChain(
                                    baseAddress: ptrAddr,
                                    baseSectionName: reg.name,
                                    offsets: newOffsets,
                                    resolvedAddress: targetAddress
                                ))
                                if found.count >= maxResults {
                                    return
                                }
                                if depth < maxDepth && nextFrontier.count < 5000 {
                                    nextFrontier.append(Node(addr: ptrAddr, offsets: newOffsets))
                                }
                            }
                        }
                        if found.count >= maxResults { break }
                    }
                }
                progress(0.5 + 0.5 * Double(rIdx + 1) / Double(regions.count), "Depth \(depth): \(found.count) chains...")
                if found.count >= maxResults { break }
            }
            frontier = nextFrontier
            if frontier.isEmpty || found.count >= maxResults { break }
        }

        progress(1.0, "Pointer scan complete: \(found.count) chains")
        return found
    }

    // MARK: - Helpers

    private static func scanBuffer(
        data: Data,
        baseOffset: Int,
        maxStart: Int,
        slice: SectionSlice,
        elemSize: Int,
        step: Int,
        valueType: ScanValueType,
        compareType: ScanCompareType,
        primary: Data?,
        secondary: Data?,
        aobPattern: [(byte: UInt8, isWildcard: Bool)]?,
        isHex: Bool,
        out: inout [ScanResult]
    ) {
        data.withUnsafeBytes { rawBuf in
            guard let bufBase = rawBuf.baseAddress else { return }
            let startPtr = bufBase.advanced(by: baseOffset)
            var i = 0
            while i <= maxStart {
                let curPtr = startPtr.advanced(by: i)
                if matchesPtr(
                    candidate: curPtr,
                    candidateLen: elemSize,
                    previous: nil,
                    valueType: valueType,
                    compareType: compareType,
                    primary: primary,
                    secondary: secondary,
                    aobPattern: aobPattern
                ) {
                    let matchedBytes = Data(bytes: curPtr, count: elemSize)
                    out.append(ScanResult(
                        address: slice.startAddress + UInt64(i),
                        sectionIndex: slice.sectionIndex,
                        sectionName: slice.sectionName,
                        valueBytes: matchedBytes,
                        previousBytes: matchedBytes,
                        valueType: valueType,
                        isHex: isHex
                    ))
                }
                i += step
            }
        }
    }

    private static func findSection(for address: UInt64, in sortedSections: [MemorySection]) -> MemorySection? {
        var lo = 0
        var hi = sortedSections.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let sec = sortedSections[mid]
            if address < sec.start {
                hi = mid - 1
            } else if address >= sec.end {
                lo = mid + 1
            } else {
                return sec
            }
        }
        return nil
    }

    private static func matchesPtr(
        candidate: UnsafeRawPointer,
        candidateLen: Int,
        previous: UnsafeRawPointer?,
        valueType: ScanValueType,
        compareType: ScanCompareType,
        primary: Data?,
        secondary: Data?,
        aobPattern: [(byte: UInt8, isWildcard: Bool)]?
    ) -> Bool {
        if valueType == .byteArray {
            guard let pattern = aobPattern, candidateLen == pattern.count else { return false }
            let bytes = candidate.assumingMemoryBound(to: UInt8.self)
            for i in 0..<pattern.count {
                if !pattern[i].isWildcard && bytes[i] != pattern[i].byte {
                    return false
                }
            }
            return true
        }

        if valueType == .string {
            guard let primary, candidateLen == primary.count else { return false }
            return primary.withUnsafeBytes { pBuf in
                guard let pBase = pBuf.baseAddress else { return false }
                switch compareType {
                case .exactValue:
                    return memcmp(candidate, pBase, candidateLen) == 0
                case .changedValue:
                    return previous.map { memcmp(candidate, $0, candidateLen) != 0 } ?? false
                case .unchangedValue:
                    return previous.map { memcmp(candidate, $0, candidateLen) == 0 } ?? false
                default:
                    return memcmp(candidate, pBase, candidateLen) == 0
                }
            }
        }

        switch valueType {
        case .uint8:
            return compareNumeric(
                candidate.loadUnaligned(as: UInt8.self),
                previous?.loadUnaligned(as: UInt8.self),
                primary?.withUnsafeBytes { $0.loadUnaligned(as: UInt8.self) },
                secondary?.withUnsafeBytes { $0.loadUnaligned(as: UInt8.self) },
                compareType
            )
        case .int8:
            return compareNumeric(
                candidate.loadUnaligned(as: Int8.self),
                previous?.loadUnaligned(as: Int8.self),
                primary?.withUnsafeBytes { $0.loadUnaligned(as: Int8.self) },
                secondary?.withUnsafeBytes { $0.loadUnaligned(as: Int8.self) },
                compareType
            )
        case .uint16:
            return compareNumeric(
                UInt16(littleEndian: candidate.loadUnaligned(as: UInt16.self)),
                previous.map { UInt16(littleEndian: $0.loadUnaligned(as: UInt16.self)) },
                primary.map { UInt16(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }) },
                secondary.map { UInt16(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: UInt16.self) }) },
                compareType
            )
        case .int16:
            return compareNumeric(
                Int16(littleEndian: candidate.loadUnaligned(as: Int16.self)),
                previous.map { Int16(littleEndian: $0.loadUnaligned(as: Int16.self)) },
                primary.map { Int16(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: Int16.self) }) },
                secondary.map { Int16(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: Int16.self) }) },
                compareType
            )
        case .uint32:
            return compareNumeric(
                UInt32(littleEndian: candidate.loadUnaligned(as: UInt32.self)),
                previous.map { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) },
                primary.map { UInt32(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }) },
                secondary.map { UInt32(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }) },
                compareType
            )
        case .int32:
            return compareNumeric(
                Int32(littleEndian: candidate.loadUnaligned(as: Int32.self)),
                previous.map { Int32(littleEndian: $0.loadUnaligned(as: Int32.self)) },
                primary.map { Int32(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }) },
                secondary.map { Int32(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }) },
                compareType
            )
        case .uint64:
            return compareNumeric(
                UInt64(littleEndian: candidate.loadUnaligned(as: UInt64.self)),
                previous.map { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) },
                primary.map { UInt64(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }) },
                secondary.map { UInt64(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }) },
                compareType
            )
        case .int64:
            return compareNumeric(
                Int64(littleEndian: candidate.loadUnaligned(as: Int64.self)),
                previous.map { Int64(littleEndian: $0.loadUnaligned(as: Int64.self)) },
                primary.map { Int64(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }) },
                secondary.map { Int64(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }) },
                compareType
            )
        case .float:
            let cur = Float(bitPattern: UInt32(littleEndian: candidate.loadUnaligned(as: UInt32.self)))
            let prev = previous.map { Float(bitPattern: UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
            let p1 = primary.map { Float(bitPattern: UInt32(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })) }
            let p2 = secondary.map { Float(bitPattern: UInt32(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })) }
            return compareFloat(cur, prev, p1, p2, compareType)
        case .double:
            let cur = Double(bitPattern: UInt64(littleEndian: candidate.loadUnaligned(as: UInt64.self)))
            let prev = previous.map { Double(bitPattern: UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self))) }
            let p1 = primary.map { Double(bitPattern: UInt64(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })) }
            let p2 = secondary.map { Double(bitPattern: UInt64(littleEndian: $0.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })) }
            return compareFloat(cur, prev, p1, p2, compareType)
        case .byteArray, .string:
            return false
        }
    }

    private static func compareNumeric<T: Numeric & Comparable>(
        _ cur: T, _ prev: T?, _ p1: T?, _ p2: T?, _ mode: ScanCompareType
    ) -> Bool {
        switch mode {
        case .exactValue: return p1.map { cur == $0 } ?? false
        case .fuzzyValue: return p1.map { cur == $0 } ?? false
        case .biggerThan: return p1.map { cur > $0 } ?? false
        case .smallerThan: return p1.map { cur < $0 } ?? false
        case .valueBetween:
            guard let p1, let p2 else { return false }
            let lo = min(p1, p2), hi = max(p1, p2)
            return cur >= lo && cur <= hi
        case .increasedValue: return prev.map { cur > $0 } ?? false
        case .increasedValueBy:
            guard let prev, let p1 else { return false }
            return cur == prev + p1
        case .decreasedValue: return prev.map { cur < $0 } ?? false
        case .decreasedValueBy:
            guard let prev, let p1 else { return false }
            return prev >= p1 && cur == prev - p1
        case .changedValue: return prev.map { cur != $0 } ?? false
        case .unchangedValue: return prev.map { cur == $0 } ?? false
        case .unknownInitialValue: return true
        }
    }

    private static func compareFloat<T: FloatingPoint>(
        _ cur: T, _ prev: T?, _ p1: T?, _ p2: T?, _ mode: ScanCompareType
    ) -> Bool {
        if cur.isNaN { return false }
        switch mode {
        case .exactValue:
            guard let p1 else { return false }
            return abs(cur - p1) < T(1) / T(1000)
        case .fuzzyValue:
            guard let p1 else { return false }
            return abs(cur - p1) <= T(1)
        case .biggerThan: return p1.map { cur > $0 } ?? false
        case .smallerThan: return p1.map { cur < $0 } ?? false
        case .valueBetween:
            guard let p1, let p2 else { return false }
            let lo = min(p1, p2), hi = max(p1, p2)
            return cur >= lo && cur <= hi
        case .increasedValue: return prev.map { cur > $0 } ?? false
        case .increasedValueBy:
            guard let prev, let p1 else { return false }
            return abs((cur - prev) - p1) < T(1) / T(1000)
        case .decreasedValue: return prev.map { cur < $0 } ?? false
        case .decreasedValueBy:
            guard let prev, let p1 else { return false }
            return abs((prev - cur) - p1) < T(1) / T(1000)
        case .changedValue: return prev.map { cur != $0 } ?? false
        case .unchangedValue: return prev.map { cur == $0 } ?? false
        case .unknownInitialValue: return true
        }
    }
}
