import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

/// Moves accounts between phones using the same QR "Transfer accounts" format as Google Authenticator.
@MainActor
struct TransferAccountsView: View {
    @EnvironmentObject private var vault: OTPVault
    @Environment(\.dismiss) private var dismiss
    @State private var scan = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        ExportSelectionView()
                    } label: {
                        Label("Export accounts", systemImage: "square.and.arrow.up")
                    }
                    .disabled(vault.accounts.isEmpty)
                } footer: {
                    Text("Create QR codes that another phone can scan with ItamarOS Authenticator or Google Authenticator.")
                }
                Section {
                    Button { scan = true } label: {
                        Label("Import accounts", systemImage: "qrcode.viewfinder")
                    }
                } footer: {
                    Text("On your old phone, open Google Authenticator → Transfer accounts → Export accounts, then scan each QR code it shows.")
                }
            }
            .navigationTitle("Transfer Accounts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $scan) {
                QRScannerSheet { value in
                    scan = false
                    vault.importLink(value)
                }
            }
        }
    }
}

@MainActor
struct ExportSelectionView: View {
    @EnvironmentObject private var vault: OTPVault
    @State private var selected: Set<UUID> = []
    @State private var codes: [UIImage] = []
    @State private var omitted = 0
    @State private var showCodes = false
    @State private var didLoad = false

    var body: some View {
        List {
            Section {
                ForEach(vault.accounts) { entry in
                    Button {
                        if selected.contains(entry.id) { selected.remove(entry.id) } else { selected.insert(entry.id) }
                    } label: {
                        HStack {
                            Image(systemName: selected.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected.contains(entry.id) ? Color.mint : Color.secondary)
                            VStack(alignment: .leading) {
                                Text(entry.issuer.isEmpty ? entry.label : entry.issuer).foregroundStyle(.primary)
                                if !entry.issuer.isEmpty {
                                    Text(entry.label).font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            } header: {
                Text("\(selected.count) of \(vault.accounts.count) selected")
            } footer: {
                Text("Anyone who sees these QR codes can generate your verification codes. Only show them to your own device.")
            }
        }
        .navigationTitle("Select Accounts")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Next") { Task { await export() } }.disabled(selected.isEmpty)
            }
        }
        .onAppear {
            guard !didLoad else { return }
            didLoad = true
            selected = Set(vault.accounts.map(\.id))
        }
        .fullScreenCover(isPresented: $showCodes) {
            ExportCodesView(codes: codes, omitted: omitted) {
                showCodes = false
                codes = []
            }
        }
    }

    private func export() async {
        guard await vault.authenticateDevice(reason: "Export your authenticator accounts") else { return }
        let result = vault.exportLinks(for: selected)
        let images = result.links.compactMap(QRImageGenerator.image(for:))
        guard !images.isEmpty else {
            vault.message = "None of the selected accounts can be exported in the Google Authenticator format."
            return
        }
        codes = images
        omitted = result.omitted
        showCodes = true
    }
}

struct ExportCodesView: View {
    let codes: [UIImage]
    let omitted: Int
    let done: () -> Void
    @State private var page = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text("Scan this QR code with your new phone")
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                TabView(selection: $page) {
                    ForEach(codes.indices, id: \.self) { index in
                        Image(uiImage: codes[index])
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .padding(16)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 16))
                            .padding(.horizontal, 32)
                            .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: codes.count > 1 ? .always : .never))
                .frame(maxHeight: 420)
                if codes.count > 1 {
                    Text("QR code \(page + 1) of \(codes.count) — swipe to see the next one")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if omitted > 0 {
                    Text("\(omitted) account(s) use settings Google Authenticator cannot represent and were left out.")
                        .font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center)
                }
                Spacer()
            }
            .padding()
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Done", action: done) } }
        }
    }
}

enum QRImageGenerator {
    private static let context = CIContext()

    static func image(for text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = context.createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
