import SwiftUI
import AppKit

struct CheatListView: View {
    @EnvironmentObject var app: AppState
    @State private var showAddModal = false
    @State private var showBatchEditModal = false

    @State private var newAddr = ""
    @State private var newDesc = "New Cheat"
    @State private var newType: ScanValueType = .uint32
    @State private var newValue = "0"
    @State private var newIsHex = false
    @State private var newGroup = ""

    @State private var batchValue = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button("Add Address") {
                    showAddModal = true
                }
                Button("Batch Edit Value") {
                    showBatchEditModal = true
                }
                .disabled(app.selectedCheatIDs.isEmpty)

                Button("Delete Selected") {
                    app.cheats.removeAll { app.selectedCheatIDs.contains($0.id) }
                    app.selectedCheatIDs.removeAll()
                }
                .disabled(app.selectedCheatIDs.isEmpty)

                Divider().frame(height: 18)

                Button("Open .cht") { app.openCHTFile() }
                Button("Save .cht") { app.saveCHTFile() }
                    .disabled(app.cheats.isEmpty)

                Spacer()

                Toggle("Freeze Timer", isOn: $app.isFreezeActive)
                    .toggleStyle(.checkbox)

                HStack(spacing: 4) {
                    Text("Interval:")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    TextField("ms", value: $app.freezeIntervalMs, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 55)
                        .onSubmit { app.updateFreezeInterval() }
                    Text("ms")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            Table(of: CheatEntry.self, selection: $app.selectedCheatIDs) {
                TableColumn("Lock") { entry in
                    if let idx = app.cheats.firstIndex(where: { $0.id == entry.id }) {
                        Toggle("", isOn: $app.cheats[idx].isLocked)
                            .labelsHidden()
                    }
                }
                .width(40)

                TableColumn("Description") { entry in
                    if let idx = app.cheats.firstIndex(where: { $0.id == entry.id }) {
                        TextField("Description", text: $app.cheats[idx].description)
                            .textFieldStyle(.plain)
                    }
                }
                .width(min: 120, ideal: 180)

                TableColumn("Address") { entry in
                    Text(entry.addressDisplay)
                        .font(.system(.body, design: .monospaced))
                }
                .width(min: 150, ideal: 190)

                TableColumn("Type") { entry in
                    if let idx = app.cheats.firstIndex(where: { $0.id == entry.id }) {
                        Picker("", selection: $app.cheats[idx].valueType) {
                            ForEach(ScanValueType.allCases) { t in
                                Text(t.shortName).tag(t)
                            }
                        }
                        .labelsHidden()
                    }
                }
                .width(105)

                TableColumn("Value") { entry in
                    if let idx = app.cheats.firstIndex(where: { $0.id == entry.id }) {
                        HStack(spacing: 4) {
                            TextField("Value", text: $app.cheats[idx].valueString)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .onSubmit {
                                    app.writeCheat(app.cheats[idx])
                                }
                            Button("Set") {
                                app.writeCheat(app.cheats[idx])
                            }
                            .controlSize(.small)
                            .disabled(!app.isConnected || app.selectedProcess == nil)
                        }
                    }
                }
                .width(min: 140, ideal: 170)

                TableColumn("Hex") { entry in
                    if let idx = app.cheats.firstIndex(where: { $0.id == entry.id }) {
                        Toggle("", isOn: $app.cheats[idx].isHex)
                            .labelsHidden()
                    }
                }
                .width(38)

                TableColumn("Group") { entry in
                    if let idx = app.cheats.firstIndex(where: { $0.id == entry.id }) {
                        TextField("Group", text: $app.cheats[idx].group)
                            .textFieldStyle(.plain)
                    }
                }
                .width(min: 70, ideal: 100)
            } rows: {
                ForEach(app.cheats) { entry in
                    TableRow(entry)
                }
            }
            .contextMenu(forSelectionType: UUID.self) { ids in
                let matched = app.cheats.filter { ids.contains($0.id) }
                Button("Write Selected to PS4") {
                    matched.forEach { app.writeCheat($0) }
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
                        NSPasteboard.general.setString(first.addressDisplay, forType: .string)
                    }
                }
                Divider()
                Button("Delete", role: .destructive) {
                    app.cheats.removeAll { ids.contains($0.id) }
                }
            }
        }
        .sheet(isPresented: $showAddModal) {
            addAddressSheet
        }
        .sheet(isPresented: $showBatchEditModal) {
            batchEditSheet
        }
    }

    private var addAddressSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Manual Address").font(.headline)
            Form {
                TextField("Address (Hex)", text: $newAddr)
                TextField("Description", text: $newDesc)
                Picker("Type", selection: $newType) {
                    ForEach(ScanValueType.allCases) { t in
                        Text(t.displayName).tag(t)
                    }
                }
                TextField("Value", text: $newValue)
                Toggle("Hex Value", isOn: $newIsHex)
                TextField("Group", text: $newGroup)
            }
            HStack {
                Spacer()
                Button("Cancel") { showAddModal = false }
                Button("Add") {
                    if let addr = ValueCodec.parseAddress(newAddr) {
                        app.cheats.append(CheatEntry(
                            isLocked: false,
                            description: newDesc,
                            address: addr,
                            valueType: newType,
                            valueString: newValue,
                            isHex: newIsHex,
                            group: newGroup
                        ))
                        showAddModal = false
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: 360)
    }

    private var batchEditSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Batch Edit \(app.selectedCheatIDs.count) Cheat(s)").font(.headline)
            TextField("New Value", text: $batchValue)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { showBatchEditModal = false }
                Button("Apply & Write") {
                    for i in app.cheats.indices where app.selectedCheatIDs.contains(app.cheats[i].id) {
                        app.cheats[i].valueString = batchValue
                        app.writeCheat(app.cheats[i])
                    }
                    showBatchEditModal = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(width: 320)
    }
}
