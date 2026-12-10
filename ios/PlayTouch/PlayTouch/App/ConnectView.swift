import SwiftUI

@MainActor
final class ConnectModel: ObservableObject {
    @Published var hasSaved = false
    @Published var hasPaired = false
    @Published var message: String?
    @Published var busy = false
    var onConnect: (String) -> Void = { _ in }
    var onScan: () -> Void = {}
    var onUnlock: () -> Void = {}
    var onForget: () -> Void = {}
    var onOpenLibrary: () -> Void = {}
}

struct ConnectView: View {
    @ObservedObject var model: ConnectModel
    @State private var text = ""
    @State private var confirmForget = false

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 36) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("PlayTouch").font(.largeTitle.bold())
                    Text("Control a PlayCover game on your Mac from this iPhone, over the same Wi-Fi.")
                        .font(.callout).foregroundStyle(.secondary)
                    if !model.hasPaired {
                        Text("To see your PlayCover games here, run \"python3 daemon.py --pair\" on the Mac and scan the QR code once.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let m = model.message {
                        Text(m).font(.footnote).foregroundStyle(.orange).padding(.top, 6)
                    }
                }
                .frame(maxWidth: 260, alignment: .leading)

                VStack(alignment: .leading, spacing: 14) {
                    if model.hasPaired {
                        Button { model.onOpenLibrary() } label: {
                            Label("Open game library", systemImage: "square.grid.2x2.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large).disabled(model.busy)
                        Divider()
                    }
                    if model.hasSaved {
                        Button { model.onUnlock() } label: {
                            Label("Reconnect with Face ID", systemImage: "faceid").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large).disabled(model.busy)
                        Divider()
                    }
                    if model.hasSaved || model.hasPaired {
                        Button { model.onScan() } label: {
                            Label("Scan QR code", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered).controlSize(.large).disabled(model.busy)
                    } else {
                        Button { model.onScan() } label: {
                            Label("Scan QR code", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large).disabled(model.busy)
                    }

                    HStack {
                        TextField("https://192.168.x.x:19470/#token", text: $text)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .keyboardType(.URL).textFieldStyle(.roundedBorder)
                            .submitLabel(.go).onSubmit { model.onConnect(text) }
                        Button("Paste") { if let s = UIPasteboard.general.string { text = s } }
                            .buttonStyle(.bordered)
                    }
                    Button("Connect") { model.onConnect(text) }
                        .buttonStyle(.bordered).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.busy)

                    if model.hasSaved || model.hasPaired {
                        Button("Forget saved connection", role: .destructive) { confirmForget = true }
                            .font(.footnote)
                    }
                }
                .frame(maxWidth: 380)
            }
            .padding(.horizontal, 28).padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .background(Color(.systemBackground))
        .confirmationDialog("Forget the saved address, token and certificate fingerprint?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget", role: .destructive) { model.onForget() }
            Button("Cancel", role: .cancel) {}
        }
    }
}
