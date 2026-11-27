import SwiftUI
import AppKit

struct SendPayloadSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) var dismiss

    @State private var portText: String = "9020"
    @State private var selectedFileURL: URL?
    @State private var notifyText: String = "PS4 Cheater Connected!"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Send Payload & Console Tools")
                .font(.headline)

            GroupBox("Send BinLoader Payload (.bin)") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("PS4 IP:")
                            .frame(width: 70, alignment: .leading)
                        TextField("192.168.1.100", text: $app.ps4IP)
                            .textFieldStyle(.roundedBorder)
                        Button("Auto-Find") {
                            app.discoverPS4()
                        }
                    }

                    HStack {
                        Text("Port:")
                            .frame(width: 70, alignment: .leading)
                        TextField("9020", text: $portText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                        Button("9020") { portText = "9020" }.controlSize(.small)
                        Button("9021") { portText = "9021" }.controlSize(.small)
                        Button("9090 (GoldHEN)") { portText = "9090" }.controlSize(.small)
                    }

                    HStack {
                        Text("Payload:")
                            .frame(width: 70, alignment: .leading)
                        Text(selectedFileURL?.lastPathComponent ?? "No .bin selected (e.g. ps4debug.bin)")
                            .font(.caption)
                            .foregroundColor(selectedFileURL == nil ? .secondary : .primary)
                            .lineLimit(1)
                        Spacer()
                        Button("Browse .bin...") {
                            let panel = NSOpenPanel()
                            panel.allowedContentTypes = [.init(filenameExtension: "bin")!, .data]
                            panel.allowsMultipleSelection = false
                            if panel.runModal() == .OK {
                                selectedFileURL = panel.url
                            }
                        }
                    }

                    HStack {
                        Spacer()
                        Button("Send Payload") {
                            if let url = selectedFileURL, let port = UInt16(portText) {
                                app.sendPayload(url: url, port: port)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(selectedFileURL == nil || UInt16(portText) == nil || app.isBusy)
                    }
                }
                .padding(8)
            }

            GroupBox("PS4 On-Screen Notification") {
                HStack {
                    TextField("Message", text: $notifyText)
                        .textFieldStyle(.roundedBorder)
                    Button("Send Notify") {
                        app.sendNotify(notifyText)
                    }
                    .disabled(!app.isConnected)
                }
                .padding(8)
            }

            HStack {
                Spacer()
                Button("Close") { dismiss() }
            }
        }
        .padding(18)
        .frame(width: 480)
    }
}
