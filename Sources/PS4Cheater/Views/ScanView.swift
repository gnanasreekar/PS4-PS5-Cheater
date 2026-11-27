import SwiftUI
import AppKit

struct ScanView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        VStack(spacing: 0) {
            scanControlBar
                .padding(10)
                .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            HSplitView {
                sectionsPanel
                    .frame(minWidth: 300, idealWidth: 380)

                resultsPanel
                    .frame(minWidth: 380, idealWidth: 540)
            }
        }
    }

    private var scanControlBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TextField(
                    app.scanCompareType.needsPrimaryValue ? "Value" : "N/A",
                    text: $app.scanPrimaryInput
                )
                .textFieldStyle(.roundedBorder)
                .disabled(!app.scanCompareType.needsPrimaryValue)
                .frame(minWidth: 130)
                .onSubmit {
                    if app.hasFirstScanned { app.startNextScan() } else { app.startFirstScan() }
                }

                if app.scanCompareType.needsSecondaryValue {
                    Text("to").foregroundColor(.secondary)
                    TextField("Max Value", text: $app.scanSecondaryInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 110)
                }

                Toggle("Hex", isOn: $app.scanIsHex)
                    .toggleStyle(.checkbox)
                    .disabled(!app.scanValueType.isInteger)

                Picker("Type", selection: $app.scanValueType) {
                    ForEach(ScanValueType.allCases) { t in
                        Text(t.displayName).tag(t)
                    }
                }
                .frame(width: 190)
                .disabled(app.hasFirstScanned)
                .onChange(of: app.scanValueType) { newVal in
                    app.scanAlignment = newVal.defaultAlignment
                }

                Picker("Compare", selection: $app.scanCompareType) {
                    let cases = app.hasFirstScanned ? ScanCompareType.nextScanCases : ScanCompareType.firstScanCases
                    ForEach(cases) { c in
                        Text(c.displayName).tag(c)
                    }
                }
                .frame(width: 190)

                Picker("Align", selection: $app.scanAlignment) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                    Text("4").tag(4)
                    Text("8").tag(8)
                }
                .frame(width: 95)
                .disabled(app.hasFirstScanned)

                Picker("Mode", selection: $app.scanExecutionMode) {
                    ForEach(ScanExecutionMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .frame(width: 145)
                .disabled(app.hasFirstScanned)

                Spacer()
            }

            HStack(spacing: 8) {
                if !app.hasFirstScanned {
                    Button("First Scan") {
                        app.startFirstScan()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!app.isConnected || app.selectedProcess == nil || app.isScanning)
                } else {
                    Button("Next Scan") {
                        app.startNextScan()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!app.isConnected || app.selectedProcess == nil || app.isScanning)

                    Button("New Scan") {
                        app.resetScan()
                    }
                    .disabled(app.isScanning)
                }

                if app.isScanning {
                    Button("Cancel") {
                        app.cancelScan()
                    }
                    .tint(.red)
                }

                Button("Refresh Values") {
                    app.refreshScanResults()
                }
                .disabled(!app.isConnected || app.scanResults.isEmpty || app.isScanning)

                if app.isScanning || app.scanProgress > 0 {
                    ProgressView(value: app.scanProgress, total: 1.0)
                        .progressViewStyle(.linear)
                        .frame(width: 180)
                    Text("\(Int(app.scanProgress * 100))%")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .frame(width: 34, alignment: .trailing)
                }

                if app.isScanning || app.scanElapsedSeconds > 0 {
                    Label(String(format: "%.1fs", app.scanElapsedSeconds), systemImage: "timer")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(app.isScanning ? .accentColor : .secondary)
                }

                Text(app.scanStatusText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                Spacer()
            }
        }
    }

    private var sectionsPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Sections")
                    .font(.headline)
                Spacer()
                Text("Selected: \(app.selectedSectionCount) / \(app.totalSectionCount) (\(app.selectedMemoryFormatted))")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            HStack(spacing: 6) {
                TextField("Filter name or addr...", text: $app.sectionFilterText)
                    .textFieldStyle(.roundedBorder)
                Picker("", selection: $app.sectionProtFilter) {
                    Text("All").tag("All")
                    Text("RW").tag("RW")
                    Text("R").tag("R")
                    Text("RX").tag("RX")
                    Text("Selected").tag("Selected")
                }
                .frame(width: 85)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)

            HStack(spacing: 6) {
                Button("Select All") { app.selectAllSections(true) }
                    .controlSize(.small)
                Button("Unselect All") { app.selectAllSections(false) }
                    .controlSize(.small)
                Button("Named RW") { app.selectSmartRWSections() }
                    .controlSize(.small)
                    .help("Select named RW sections under 256 MB (~10s)")
                Toggle("Filter", isOn: $app.filterSystemAndLarge)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .help("When enabled, Select All skips system libs, non-RW, and >=256MB sections")
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)

            Divider()

            List(app.filteredSections) { sec in
                HStack(spacing: 8) {
                    Image(systemName: sec.isSelected ? "checkmark.square.fill" : "square")
                        .foregroundColor(sec.isSelected ? .accentColor : .secondary)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(sec.name.isEmpty ? "(unnamed)" : sec.name)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                            Spacer()
                            Text(sec.protString)
                                .font(.system(.caption2, design: .monospaced))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(sec.isWritable ? Color.green.opacity(0.2) : Color.gray.opacity(0.2))
                                .cornerRadius(3)
                        }
                        HStack {
                            Text("\(sec.startHex) - \(sec.endHex)")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundColor(.secondary)
                            Spacer()
                            Text(sec.sizeFormatted)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    let shift = NSEvent.modifierFlags.contains(.shift)
                    app.toggleSection(sec, shiftPressed: shift)
                }
            }
            .listStyle(.plain)
        }
    }

    private var resultsPanel: some View {
        VStack(spacing: 0) {
            HStack {
                if app.scanTotalHitCount > UInt64(app.scanResults.count) {
                    Text("Results (\(app.scanResults.count) / \(app.scanTotalHitCount))")
                        .font(.headline)
                } else {
                    Text("Results (\(app.scanResults.count))")
                        .font(.headline)
                }
                Spacer()
                Button("Add Selected to Cheats") {
                    let chosen = app.scanResults.filter { app.selectedResultIDs.contains($0.id) }
                    app.addResultsToCheatList(chosen)
                }
                .controlSize(.small)
                .disabled(app.selectedResultIDs.isEmpty)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Divider()

            Table(app.scanResults.prefix(5000), selection: $app.selectedResultIDs) {
                TableColumn("Address") { r in
                    Text(r.addressHex)
                        .font(.system(.body, design: .monospaced))
                }
                .width(min: 140, ideal: 155)

                TableColumn("Value") { r in
                    Text(r.formattedValue)
                        .font(.system(.body, design: .monospaced))
                }
                .width(min: 90, ideal: 120)

                TableColumn("Previous") { r in
                    Text(r.formattedPreviousValue)
                        .font(.system(.body, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                .width(min: 90, ideal: 120)

                TableColumn("Section") { r in
                    Text(r.sectionName)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .contextMenu(forSelectionType: UInt64.self) { ids in
                let matched = app.scanResults.filter { ids.contains($0.id) }
                Button("Add to Cheat List") {
                    app.addResultsToCheatList(matched)
                }
                if let first = matched.first {
                    Button("Open in Hex Editor") {
                        app.openInHexEditor(address: first.address)
                    }
                    Button("Find Pointer") {
                        app.openInPointerFinder(address: first.address)
                    }
                    Button("Copy Address") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(first.addressHex, forType: .string)
                    }
                }
            } primaryAction: { ids in
                let matched = app.scanResults.filter { ids.contains($0.id) }
                app.addResultsToCheatList(matched)
            }
        }
    }
}
