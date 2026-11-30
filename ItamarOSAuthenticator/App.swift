import SwiftUI
import CryptoKit
import Security
import AVFoundation
import LocalAuthentication
import UIKit
import UserNotifications
import UniformTypeIdentifiers

@main
struct ItamarOSAuthenticatorApp: App {
    @StateObject private var vault = OTPVault()
    @StateObject private var approvals = ItamarApprovals()
    @UIApplicationDelegateAdaptor(PushDelegate.self) private var push
    var body: some Scene {
        WindowGroup {
            AppHome()
                .environmentObject(vault)
                .environmentObject(approvals)
                .preferredColorScheme(.dark)
                .tint(.mint)
                .task { await approvals.refresh() }
                .onOpenURL { url in vault.importLink(url.absoluteString) }
                .onReceive(NotificationCenter.default.publisher(for: .apnsReceived)) { note in
                    if let token = note.object as? String {
                        Task { await approvals.updatePushToken(token) }
                    }
                }
        }
    }
}
extension Notification.Name {
    static let apnsReceived = Notification.Name("ItamarOSAPNSTokenReceived")
}
final class PushDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        NotificationCenter.default.post(name: .apnsReceived, object: token)
    }
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey : Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
enum SecureKeychain {
    static let service = "net.itamaros.authenticator.secure"
    static func save(_ data: Data, key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
        var payload = query
        payload[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        payload[kSecValueData as String] = data
        let code = SecItemAdd(payload as CFDictionary, nil)
        guard code == errSecSuccess else { throw VaultFailure.text("Unable to save this account securely.") }
    }
    static func read(_ key: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess {
            return result as? Data
        }
        return nil
    }
    static func remove(_ key: String) {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ] as CFDictionary)
    }
}
@MainActor
final class OTPVault: ObservableObject {
    @Published var accounts: [OTPEntry] = []
    @Published var message: String?
    @Published var toast: String?
    @Published var requireUnlock = UserDefaults.standard.bool(forKey: "requireUnlock")
    private let accountKey = "net.itamaros.authenticator.accounts"
    private var toastTask: Task<Void, Never>?

    init() {
        if let data = UserDefaults.standard.data(forKey: accountKey),
           let saved = try? JSONDecoder().decode([OTPEntry].self, from: data) {
            accounts = saved
        }
    }

    // MARK: Adding accounts

    /// Imports a scanned or opened link: a single `otpauth://` account or a Google Authenticator
    /// `otpauth-migration://` transfer code. Reports the outcome through `message`/`toast`.
    @discardableResult
    func importLink(_ value: String) -> Bool {
        do {
            if GoogleMigration.isMigrationLink(value) {
                let batch = try GoogleMigration.parse(value)
                var added = 0, duplicates = 0
                for draft in batch.accounts {
                    if try add(draft) { added += 1 } else { duplicates += 1 }
                }
                var parts = [added == 1 ? "Imported 1 account." : "Imported \(added) accounts."]
                if duplicates > 0 { parts.append("\(duplicates) already in the app.") }
                if batch.skipped > 0 { parts.append("\(batch.skipped) unsupported and skipped.") }
                message = parts.joined(separator: " ")
                return added > 0
            }
            let draft = try OTP.parseOTPAuth(value)
            if try add(draft) {
                showToast("Account added")
                return true
            }
            message = "This account is already in ItamarOS Authenticator."
            return false
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    func addManual(issuer: String, label: String, secret: String, counterBased: Bool, digits: Int) throws {
        guard let key = OTP.base32(secret), key.count >= 10 else {
            throw VaultFailure.text("The setup key must be a valid Base32 secret.")
        }
        let draft = OTPAccountDraft(issuer: issuer.trimmingCharacters(in: .whitespaces),
                                    label: label.trimmingCharacters(in: .whitespaces),
                                    method: counterBased ? "hotp" : "totp", algorithm: "SHA1",
                                    digits: digits, period: 30, counter: 0, secret: key)
        guard try add(draft) else { throw VaultFailure.text("This account is already in ItamarOS Authenticator.") }
        showToast("Account added")
    }

    /// Stores a new account. Returns false when the same secret is already stored for the same code type.
    private func add(_ draft: OTPAccountDraft) throws -> Bool {
        if accounts.contains(where: { $0.method == draft.method && secret(for: $0) == draft.secret }) {
            return false
        }
        let entry = OTPEntry(issuer: String(draft.issuer.prefix(60)),
                             label: String((draft.label.isEmpty ? "Account" : draft.label).prefix(100)),
                             method: draft.method, algorithm: draft.algorithm,
                             period: draft.period, counter: draft.counter, digits: draft.digits)
        try SecureKeychain.save(draft.secret, key: entry.id.uuidString)
        accounts.append(entry)
        persist()
        return true
    }

    // MARK: Codes

    func secret(for entry: OTPEntry) -> Data? {
        SecureKeychain.read(entry.id.uuidString)
    }

    func value(_ entry: OTPEntry, at date: Date) -> String {
        guard let key = secret(for: entry) else { return String(repeating: "-", count: entry.digits) }
        let counter: UInt64 = entry.isCounterBased
            ? entry.counter
            : UInt64(max(0, date.timeIntervalSince1970)) / UInt64(max(1, entry.period))
        return OTP.generate(secret: key, counter: counter, algorithm: entry.algorithm, digits: entry.digits)
    }

    func nextHOTP(_ entry: OTPEntry) {
        guard let i = accounts.firstIndex(where: { $0.id == entry.id }) else { return }
        if accounts[i].counter < UInt64.max { accounts[i].counter += 1 }
        persist()
    }

    func copy(_ entry: OTPEntry) {
        let code = value(entry, at: Date())
        UIPasteboard.general.setItems([[UTType.plainText.identifier: code]],
                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showToast("Code copied")
    }

    // MARK: Editing

    func rename(_ id: UUID, issuer: String, label: String) {
        guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[i].issuer = String(issuer.trimmingCharacters(in: .whitespaces).prefix(60))
        let trimmed = label.trimmingCharacters(in: .whitespaces)
        accounts[i].label = String((trimmed.isEmpty ? "Account" : trimmed).prefix(100))
        persist()
    }

    func move(from source: IndexSet, to destination: Int) {
        accounts.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    func remove(_ id: UUID) {
        SecureKeychain.remove(id.uuidString)
        accounts.removeAll { $0.id == id }
        persist()
    }

    // MARK: Transfer

    func exportLinks(for ids: Set<UUID>) -> (links: [String], omitted: Int) {
        let selected = accounts.filter { ids.contains($0.id) }.compactMap { entry in
            secret(for: entry).map { (entry, $0) }
        }
        return GoogleMigration.exportLinks(selected)
    }

    // MARK: Helpers

    func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation { toast = text }
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled else { return }
            withAnimation { self?.toast = nil }
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(accounts) {
            UserDefaults.standard.set(data, forKey: accountKey)
        }
    }

    func authenticateDevice(reason: String = "Unlock ItamarOS Authenticator") async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return true }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true
    }
}

@MainActor
struct AppHome: View {
    @EnvironmentObject private var vault: OTPVault
    @Environment(\.scenePhase) private var scenePhase
    @State private var unlocked = false
    @State private var showTransfer = false
    @State private var authenticating = false
    @State private var returningFromBackground = false

    private func unlock() async {
        guard vault.requireUnlock else { unlocked = true; return }
        guard !unlocked, !authenticating else { return }
        authenticating = true
        unlocked = await vault.authenticateDevice()
        authenticating = false
    }

    var body: some View {
        TabView {
            CodesView()
                .tabItem { Label("Codes", systemImage: "number") }
            ApprovalsView()
                .tabItem { Label("Approvals", systemImage: "shield.lefthalf.filled") }
            NavigationStack {
                Form {
                    Section("Accounts") {
                        Button { showTransfer = true } label: {
                            Label("Transfer accounts", systemImage: "arrow.left.arrow.right")
                        }
                    }
                    Section("Appearance") {
                        NavigationLink { ChangeAppIconView() } label: {
                            Label("Change App Icon", systemImage: "paintpalette.fill")
                        }
                    }
                    Section {
                        Toggle("Require device unlock", isOn: $vault.requireUnlock)
                            .onChange(of: vault.requireUnlock) { value in
                                UserDefaults.standard.set(value, forKey: "requireUnlock")
                            }
                    } header: {
                        Text("Security")
                    } footer: {
                        Text("Secrets are stored in the iOS Keychain on this device only and are never synced. Copied codes are cleared from the clipboard after 60 seconds.")
                    }
                    Section("ItamarOS") {
                        Text("ItamarOS Authenticator • Version 1.5")
                        Text("Time-based and counter-based codes, 6–8 digits")
                    }
                }
                .navigationTitle("Settings")
                .sheet(isPresented: $showTransfer) { TransferAccountsView().environmentObject(vault) }
            }
            .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .overlay {
            if vault.requireUnlock && !unlocked {
                ZStack {
                    Color.black.ignoresSafeArea()
                    VStack(spacing: 18) {
                        Image(systemName: "lock.shield.fill").font(.system(size: 52)).foregroundStyle(.mint)
                        Text("Authenticator Locked").font(.title.bold())
                        Button("Unlock with Face ID / Passcode") {
                            Task { await unlock() }
                        }.buttonStyle(.borderedProminent)
                    }.padding()
                }
            } else if scenePhase != .active {
                // Hide codes in the app switcher snapshot.
                ZStack {
                    Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
                    Image(systemName: "shield.checkered").font(.system(size: 52)).foregroundStyle(.mint)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = vault.toast {
                Text(toast)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.bottom, 70)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .task { await unlock() }
        .onChange(of: scenePhase) { phase in
            // Lock again whenever the app leaves the screen, like Google Authenticator's privacy screen.
            // Only prompt automatically after a real return from the background, so a cancelled
            // Face ID sheet (which also toggles inactive/active) doesn't re-prompt in a loop.
            if phase == .background {
                if vault.requireUnlock { unlocked = false }
                returningFromBackground = true
            }
            if phase == .active && returningFromBackground {
                returningFromBackground = false
                Task { await unlock() }
            }
        }
        .alert("ItamarOS Authenticator", isPresented: Binding(
            get: { vault.message != nil },
            set: { if !$0 { vault.message = nil } })) {
            Button("OK") { vault.message = nil }
        } message: {
            Text(vault.message ?? "")
        }
    }
}
