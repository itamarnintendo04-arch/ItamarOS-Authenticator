import SwiftUI

@MainActor
struct CodesView: View {
    @EnvironmentObject private var vault: OTPVault
    @State private var addAccount = false
    @State private var search = ""
    @State private var editing: OTPEntry?
    @State private var pendingDelete: OTPEntry?

    private var visible: [OTPEntry] {
        guard !search.isEmpty else { return vault.accounts }
        return vault.accounts.filter { ($0.issuer + " " + $0.label).localizedCaseInsensitiveContains(search) }
    }

    // Reordering is only meaningful on the full, unfiltered list.
    private var moveAction: ((IndexSet, Int) -> Void)? {
        guard search.isEmpty else { return nil }
        return { source, destination in vault.move(from: source, to: destination) }
    }

    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                List {
                    if vault.accounts.isEmpty {
                        ContentUnavailablePlaceholder()
                    }
                    ForEach(visible) { item in
                        CodeRow(entry: item, date: tick.date)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) { pendingDelete = item } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                Button { editing = item } label: {
                                    Label("Edit", systemImage: "pencil")
                                }.tint(.indigo)
                            }
                            .contextMenu {
                                Button { vault.copy(item) } label: { Label("Copy code", systemImage: "doc.on.doc") }
                                Button { editing = item } label: { Label("Edit", systemImage: "pencil") }
                                Button(role: .destructive) { pendingDelete = item } label: { Label("Delete", systemImage: "trash") }
                            }
                    }
                    .onMove(perform: moveAction)
                }
                .searchable(text: $search, prompt: "Search accounts")
            }
            .navigationTitle("Authenticator")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if !vault.accounts.isEmpty { EditButton() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { addAccount = true } label: { Image(systemName: "plus.circle.fill") }
                        .accessibilityLabel("Add account")
                }
            }
            .sheet(isPresented: $addAccount) { AddAccountView().environmentObject(vault) }
            .sheet(item: $editing) { entry in EditAccountView(entry: entry).environmentObject(vault) }
            .alert("Delete account?", isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }), presenting: pendingDelete) { entry in
                Button("Delete", role: .destructive) { vault.remove(entry.id) }
                Button("Cancel", role: .cancel) {}
            } message: { entry in
                Text("Deleting \(entry.issuer.isEmpty ? entry.label : entry.issuer) won't turn off 2-Step Verification for it. Make sure you have another way to sign in before you delete it.")
            }
        }
    }
}

@MainActor
struct CodeRow: View {
    @EnvironmentObject private var vault: OTPVault
    let entry: OTPEntry
    let date: Date

    var body: some View {
        let code = vault.value(entry, at: date)
        let remaining = entry.period - (Int(date.timeIntervalSince1970) % max(1, entry.period))
        let expiring = !entry.isCounterBased && remaining <= 5
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.issuer.isEmpty ? entry.label : "\(entry.issuer) (\(entry.label))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(OTP.grouped(code))
                    .font(.system(size: 36, weight: .semibold, design: .monospaced))
                    .foregroundStyle(expiring ? Color.red : Color.mint)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                    .privacySensitive()
            }
            Spacer(minLength: 0)
            if entry.isCounterBased {
                Button { vault.nextHOTP(entry) } label: {
                    Image(systemName: "arrow.clockwise").font(.title3)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Generate next code")
            } else {
                CountdownRing(remaining: remaining, period: entry.period, expiring: expiring)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { vault.copy(entry) }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Double tap to copy the code")
    }
}

struct CountdownRing: View {
    let remaining: Int
    let period: Int
    let expiring: Bool

    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 4)
            Circle()
                .trim(from: 0, to: CGFloat(remaining) / CGFloat(max(1, period)))
                .stroke(expiring ? Color.red : Color.mint, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 1), value: remaining)
            Text("\(remaining)")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(expiring ? Color.red : Color.secondary)
        }
        .frame(width: 30, height: 30)
        .accessibilityLabel("\(remaining) seconds remaining")
    }
}

struct ContentUnavailablePlaceholder: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "shield.checkered").font(.system(size: 42)).foregroundStyle(.mint)
            Text("No accounts yet").font(.headline)
            Text("Tap + to scan a QR code, enter a setup key or import accounts from Google Authenticator. Your codes are generated offline.")
                .font(.subheadline).multilineTextAlignment(.center).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 45)
        .listRowBackground(Color.clear)
    }
}

@MainActor
struct EditAccountView: View {
    @EnvironmentObject private var vault: OTPVault
    @Environment(\.dismiss) private var dismiss
    let entry: OTPEntry
    @State private var issuer: String
    @State private var label: String

    init(entry: OTPEntry) {
        self.entry = entry
        _issuer = State(initialValue: entry.issuer)
        _label = State(initialValue: entry.label)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Account") {
                    TextField("Service", text: $issuer)
                    TextField("Account email or username", text: $label)
                        .textInputAutocapitalization(.never)
                }
                Section("Details") {
                    LabeledContent("Type", value: entry.isCounterBased ? "Counter based" : "Time based (\(entry.period)s)")
                    LabeledContent("Digits", value: "\(entry.digits)")
                    LabeledContent("Algorithm", value: entry.algorithm)
                }
            }
            .navigationTitle("Edit Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Save") {
                        vault.rename(entry.id, issuer: issuer, label: label)
                        dismiss()
                    }
                    .disabled(label.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
