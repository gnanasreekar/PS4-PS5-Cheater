import SwiftUI

struct ContentView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        VStack(spacing: 0) {
            topConnectionBar
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            TabView(selection: $app.activeTab) {
                ScanView()
                    .tabItem { Label(AppTab.scan.rawValue, systemImage: AppTab.scan.icon) }
                    .tag(AppTab.scan)

                CheatListView()
                    .tabItem { Label("\(AppTab.cheats.rawValue) (\(app.cheats.count))", systemImage: AppTab.cheats.icon) }
                    .tag(AppTab.cheats)

                HexEditorView()
                    .tabItem { Label(AppTab.hex.rawValue, systemImage: AppTab.hex.icon) }
                    .tag(AppTab.hex)

                PointerFinderView()
                    .tabItem { Label(AppTab.pointer.rawValue, systemImage: AppTab.pointer.icon) }
                    .tag(AppTab.pointer)

                consoleLogView
                    .tabItem { Label(AppTab.console.rawValue, systemImage: AppTab.console.icon) }
                    .tag(AppTab.console)
            }

            Divider()

            statusFooter
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 980, minHeight: 640)
        .sheet(isPresented: $app.showPayloadSheet) {
            SendPayloadSheet()
        }
    }

    private var topConnectionBar: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(app.isConnected ? Color.green : Color.red.opacity(0.75))
                .frame(width: 9, height: 9)

            Text("PS4 IP:")
                .font(.caption)
                .foregroundColor(.secondary)

            TextField("192.168.1.100", text: $app.ps4IP)
                .textFieldStyle(.roundedBorder)
                .frame(width: 135)
                .disabled(app.isConnected)
                .onSubmit {
                    if !app.isConnected { app.connect() }
                }

            Button("Find") {
                app.discoverPS4()
            }
            .disabled(app.isConnected || app.isBusy)

            if app.isConnected {
                Button("Disconnect") {
                    app.disconnect()
                }
                .tint(.red)
            } else {
                Button("Connect") {
                    app.connect()
                }
                .buttonStyle(.borderedProminent)
                .disabled(app.isBusy)
            }

            Button("Send Payload...") {
                app.showPayloadSheet = true
            }

            Divider().frame(height: 18)

            Text("Process:")
                .font(.caption)
                .foregroundColor(.secondary)

            Picker("", selection: Binding(
                get: { app.selectedProcess?.pid ?? -1 },
                set: { newPid in
                    if let proc = app.processes.first(where: { $0.pid == newPid }) {
                        Task { await app.selectProcess(proc) }
                    }
                }
            )) {
                Text("Select Process...").tag(Int32(-1))
                ForEach(app.processes) { proc in
                    Text(proc.displayName).tag(proc.pid)
                }
            }
            .frame(width: 220)
            .disabled(!app.isConnected)

            Button {
                Task { await app.refreshProcesses() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Refresh Process List")
            .disabled(!app.isConnected)

            Spacer()

            if let info = app.processInfo, !info.titleID.isEmpty {
                Text("\(info.titleID)")
                    .font(.system(.caption, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.15))
                    .cornerRadius(4)
            }
        }
    }

    private var consoleLogView: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Activity Log")
                    .font(.headline)
                Spacer()
                Button("Clear") {
                    app.logs.removeAll()
                }
                .controlSize(.small)
            }
            .padding(10)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(app.logs.enumerated()), id: \.offset) { idx, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .id(idx)
                        }
                    }
                    .padding(10)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .onChange(of: app.logs.count) { _ in
                    if let last = app.logs.indices.last {
                        proxy.scrollTo(last, anchor: .bottom)
                    }
                }
            }
        }
    }

    private var statusFooter: some View {
        HStack {
            Text(app.isConnected
                 ? "Connected (\(app.ps4DebugVersion)\(app.turboScanSummary.isEmpty ? "" : " • " + app.turboScanSummary))"
                 : "Disconnected")
                .font(.caption2)
                .foregroundColor(.secondary)
            Spacer()
            if let lastLog = app.logs.last {
                Text(lastLog)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
    }
}
