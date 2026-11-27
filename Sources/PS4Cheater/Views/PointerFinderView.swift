import SwiftUI

struct PointerFinderView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Target Address:")
                    .font(.caption)
                TextField("0x...", text: $app.pointerTargetInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 180)

                Picker("Max Depth", selection: $app.pointerMaxDepth) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                    Text("3").tag(3)
                }
                .frame(width: 110)

                Text("Max Offset (Hex):")
                    .font(.caption)
                TextField("1000", text: $app.pointerMaxOffsetHex)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 80)

                Button("Find Pointers") {
                    app.startPointerScan()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!app.isConnected || app.selectedProcess == nil || app.isFindingPointers)

                if app.isFindingPointers {
                    Button("Cancel") {
                        app.cancelPointerScan()
                    }
                    .tint(.red)
                    ProgressView(value: app.pointerProgress)
                        .frame(width: 120)
                }

                Text(app.pointerStatusText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                Spacer()
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            Table(app.pointerChains) {
                TableColumn("Base Section") { c in
                    Text(c.baseSectionName.isEmpty ? "(unnamed)" : c.baseSectionName)
                        .font(.caption)
                }
                .width(min: 110, ideal: 150)

                TableColumn("Base Address") { c in
                    Text(String(format: "%016llX", c.baseAddress))
                        .font(.system(.body, design: .monospaced))
                }
                .width(min: 145, ideal: 165)

                TableColumn("Offset Chain") { c in
                    let str = c.offsets.map { off in
                        off >= 0 ? String(format: "+0x%llX", off) : String(format: "-0x%llX", -off)
                    }.joined(separator: " -> ")
                    Text(str)
                        .font(.system(.body, design: .monospaced))
                }

                TableColumn("Actions") { c in
                    HStack(spacing: 6) {
                        Button("Add to Cheats") {
                            app.addPointerToCheatList(c)
                        }
                        .controlSize(.small)
                        Button("Hex") {
                            app.openInHexEditor(address: c.baseAddress)
                        }
                        .controlSize(.small)
                    }
                }
                .width(150)
            }
        }
    }
}
