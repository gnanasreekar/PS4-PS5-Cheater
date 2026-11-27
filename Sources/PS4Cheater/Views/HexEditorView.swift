import SwiftUI

struct HexEditorView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Address:")
                    .font(.caption)
                TextField("0x...", text: $app.hexAddressInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 180)
                    .onSubmit { app.loadHexMemory() }

                Picker("Size", selection: $app.hexLength) {
                    Text("256 B").tag(256)
                    Text("512 B").tag(512)
                    Text("1 KB").tag(1024)
                    Text("2 KB").tag(2048)
                    Text("4 KB").tag(4096)
                }
                .frame(width: 110)

                Button("Read") {
                    app.loadHexMemory()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!app.isConnected || app.selectedProcess == nil)

                Button("Prev") {
                    let cur = ValueCodec.parseAddress(app.hexAddressInput) ?? app.hexBaseAddress
                    let step = UInt64(app.hexLength)
                    app.hexAddressInput = String(format: "%016llX", cur >= step ? cur - step : 0)
                    app.loadHexMemory()
                }
                .disabled(!app.isConnected || app.selectedProcess == nil)

                Button("Next") {
                    let cur = ValueCodec.parseAddress(app.hexAddressInput) ?? app.hexBaseAddress
                    app.hexAddressInput = String(format: "%016llX", cur + UInt64(app.hexLength))
                    app.loadHexMemory()
                }
                .disabled(!app.isConnected || app.selectedProcess == nil)

                Divider().frame(height: 18)

                Button("Write Changes (\(app.hexEditedBytes.count))") {
                    app.commitHexEdits()
                }
                .tint(.orange)
                .disabled(!app.isConnected || app.hexEditedBytes.isEmpty)

                Spacer()

                TextField("Find hex / ASCII", text: $app.hexSearchInput)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 160)
                    .onSubmit { app.searchHexBuffer() }
                Button("Find") { app.searchHexBuffer() }
                    .disabled(app.hexOriginalData.isEmpty)
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            if app.hexOriginalData.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Text("Enter a hex address and click Read (or right-click a scan result -> Open in Hex Editor).")
                        .foregroundColor(.secondary)
                    Spacer()
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        headerRow
                        Divider()
                        let rowCount = (app.hexOriginalData.count + 15) / 16
                        ForEach(0..<rowCount, id: \.self) { row in
                            hexRow(rowIndex: row)
                        }
                    }
                    .padding(10)
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 12) {
            Text("Offset")
                .frame(width: 145, alignment: .leading)
                .foregroundColor(.secondary)
            HStack(spacing: 4) {
                ForEach(0..<16, id: \.self) { col in
                    Text(String(format: "%02X", col))
                        .frame(width: 24, alignment: .center)
                        .foregroundColor(.secondary)
                }
            }
            Text("ASCII")
                .foregroundColor(.secondary)
            Spacer()
        }
        .font(.system(.caption, design: .monospaced))
    }

    private func hexRow(rowIndex: Int) -> some View {
        let start = rowIndex * 16
        let end = min(start + 16, app.hexOriginalData.count)
        let rowAddr = app.hexBaseAddress + UInt64(start)

        return HStack(spacing: 12) {
            Text(String(format: "%016llX", rowAddr))
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 145, alignment: .leading)

            HStack(spacing: 4) {
                ForEach(0..<16, id: \.self) { col in
                    let idx = start + col
                    if idx < end {
                        let byteVal = app.hexEditedBytes[idx] ?? app.hexOriginalData[idx]
                        let isEdited = app.hexEditedBytes[idx] != nil
                        let isMatch = app.hexSearchMatchOffset == idx
                        HexByteCell(
                            byte: byteVal,
                            isEdited: isEdited,
                            isMatched: isMatch
                        ) { newByte in
                            if newByte == app.hexOriginalData[idx] {
                                app.hexEditedBytes.removeValue(forKey: idx)
                            } else {
                                app.hexEditedBytes[idx] = newByte
                            }
                        }
                    } else {
                        Text("  ")
                            .frame(width: 24)
                    }
                }
            }

            Text(asciiString(start: start, end: end))
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.primary)

            Spacer()
        }
    }

    private func asciiString(start: Int, end: Int) -> String {
        var chars = ""
        for idx in start..<end {
            let b = app.hexEditedBytes[idx] ?? app.hexOriginalData[idx]
            if b >= 0x20 && b <= 0x7E {
                chars.append(Character(UnicodeScalar(b)))
            } else {
                chars.append(".")
            }
        }
        return chars
    }
}

private struct HexByteCell: View {
    let byte: UInt8
    let isEdited: Bool
    let isMatched: Bool
    let onCommit: (UInt8) -> Void

    @State private var text: String = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.plain)
            .multilineTextAlignment(.center)
            .font(.system(.caption, design: .monospaced))
            .frame(width: 24, height: 18)
            .background(
                isMatched ? Color.yellow.opacity(0.35) :
                isEdited ? Color.orange.opacity(0.3) :
                Color.clear
            )
            .cornerRadius(3)
            .focused($focused)
            .onAppear {
                text = String(format: "%02X", byte)
            }
            .onChange(of: byte) { newVal in
                if !focused {
                    text = String(format: "%02X", newVal)
                }
            }
            .onSubmit { commit() }
            .onChange(of: focused) { isNowFocused in
                if !isNowFocused { commit() }
            }
    }

    private func commit() {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= 2, let val = UInt8(cleaned, radix: 16) {
            onCommit(val)
            text = String(format: "%02X", val)
        } else {
            text = String(format: "%02X", byte)
        }
    }
}
