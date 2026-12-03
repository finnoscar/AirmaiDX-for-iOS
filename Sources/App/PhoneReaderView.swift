import Security
import SwiftUI
import UIKit

enum AirmaiCardLinks {
    static let invitation = URL(string: "https://testflight.apple.com/join/9TUNCCcU")!
    static let scanCapability = URL(string: "airmaicard-scan-v1://scan")!
}

struct PhoneReaderView: View {
    @EnvironmentObject private var runtime: WineRuntimeController
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var cardAppInstalled = false

    private let isPad = UIDevice.current.userInterfaceIdiom == .pad
    private let cardURL = URL(string: "airmaicard://")!
    private let legacyCardURL = URL(string: "airmai-card://")!

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SavedAimeCardPanel(suffix: runtime.savedAimeCardSuffix,
                                   save: runtime.saveAimeCard, remove: runtime.removeSavedAimeCard)
                if !isPad { appStatus }
                PhoneReaderConnectionPanel(receiver: runtime.phoneReader)
            }
            .padding(20)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .background(RuntimeTheme.background.ignoresSafeArea())
        .navigationTitle("iPhone 读卡器")
        .navigationBarTitleDisplayMode(.large)
        .onAppear(perform: refreshCardAppStatus)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshCardAppStatus() }
        }
    }

    private var appStatus: some View {
        RuntimePanel("Airmai Card", symbol: "iphone.radiowaves.left.and.right") {
            if cardAppInstalled {
                Label("已安装 Airmai Card", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Button("打开 Airmai Card", systemImage: "arrow.up.forward.app") {
                    let url = UIApplication.shared.canOpenURL(cardURL) ? cardURL : legacyCardURL
                    openURL(url)
                }
                .buttonStyle(.borderedProminent)
                Text("游戏停在刷卡页时，点击游戏里的「刷卡」，会跳转到 Airmai Card，读卡后自动返回。无需配对本机。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("要用这台 iPhone 读卡，请先安装 Airmai Card。")
                Text("通过 TestFlight 安装或更新后，回到游戏点击「刷卡」。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("在 TestFlight 获取 Airmai Card", systemImage: "arrow.down.app") {
                    openURL(AirmaiCardLinks.invitation)
                }
                .buttonStyle(.borderedProminent)
            }
            Button("重新检查", systemImage: "arrow.clockwise", action: refreshCardAppStatus)
                .buttonStyle(.bordered)
        }
    }

    private func refreshCardAppStatus() {
        cardAppInstalled = UIApplication.shared.canOpenURL(cardURL)
            || UIApplication.shared.canOpenURL(legacyCardURL)
    }
}

private struct SavedAimeCardPanel: View {
    let suffix: String?
    let save: (String) -> Bool
    let remove: () -> Bool
    @State private var editing = false
    @State private var confirmingRemoval = false
    @State private var removalFailed = false

    var body: some View {
        RuntimePanel("已保存的卡片", symbol: "creditcard") {
            if let suffix {
                Label("卡片尾号 \(suffix)", systemImage: "checkmark.circle")
                    .monospacedDigit()
                Text("进入游戏刷卡页后，轻点「刷卡」使用这张卡。长按「刷卡」可选择其他读卡方式。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("更换卡片", systemImage: "pencil", action: edit)
                    .buttonStyle(.bordered)
                Button("移除已保存的卡片", systemImage: "trash", role: .destructive) {
                    removalFailed = false
                    confirmingRemoval = true
                }
                .buttonStyle(.bordered)
                if removalFailed {
                    Text("无法移除卡片，请解锁设备后重试。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("输入卡片上的 20 位 Access Code，即可在支持卡片登录的游戏刷卡页使用。")
                    .foregroundStyle(.secondary)
                Button("添加卡片", systemImage: "plus", action: edit)
                    .buttonStyle(.bordered)
            }
        }
        .controlSize(.large)
        .sheet(isPresented: $editing) {
            SavedAimeCardEditor(replacing: suffix != nil, save: save)
        }
        .confirmationDialog("移除已保存的卡片？", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("移除已保存的卡片", role: .destructive) { removalFailed = !remove() }
        }
    }

    private func edit() {
        removalFailed = false
        editing = true
    }
}

private struct SavedAimeCardEditor: View {
    @Environment(\.dismiss) private var dismiss
    let replacing: Bool
    let save: (String) -> Bool
    @State private var draft = ""
    @State private var saveFailed = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("20 位 Access Code", text: $draft)
                        .keyboardType(.asciiCapableNumberPad)
                        .monospacedDigit()
                    if saveFailed {
                        Text("无法保存卡片，请解锁设备后重试。")
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("卡片保存在此设备的钥匙串中。请只添加你自己的卡片。")
                }
            }
            .navigationTitle(replacing ? LocalizedStringKey("更换卡片") : LocalizedStringKey("添加卡片"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if save(draft) { dismiss() } else { saveFailed = true }
                    }
                    .disabled(SavedAimeCardStore.normalize(draft) == nil)
                }
            }
        }
    }
}

enum SavedAimeCardStore {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.airmai.AirmaiDX.saved-card",
        kSecAttrAccount as String: "aime-access-code"
    ]

    static func normalize(_ input: String) -> String? {
        let code = input.filter { !$0.isWhitespace && $0 != "-" }
        guard code.utf8.count == 20, code.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return code
    }

    static func load() -> String? {
        var fields = query
        fields[kSecReturnData as String] = true
        fields[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(fields as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let value = String(data: data, encoding: .utf8) else { return nil }
        return normalize(value)
    }

    static func save(_ code: String) -> Bool {
        let data = Data(code.utf8)
        let update = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var fields = query
        fields[kSecValueData as String] = data
        fields[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(fields as CFDictionary, nil) == errSecSuccess
    }

    static func remove() -> Bool {
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

private struct PhoneReaderConnectionPanel: View {
    @ObservedObject var receiver: AirmaiCardReceiver
    @State private var showingPairing = false

    var body: some View {
        RuntimePanel("设备配对", symbol: "wifi") {
            Text("在另一台 iPhone 上安装 Airmai Card，即可为本机游戏读卡。两台设备需连接同一个 Wi-Fi。")
                .foregroundStyle(.secondary)
            if UIDevice.current.userInterfaceIdiom == .pad {
                ShareLink(item: AirmaiCardLinks.invitation) {
                    Label("将下载链接发送到 iPhone", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
            }
            if receiver.hasPairedDevice {
                Label("已配对 \(receiver.pairedCount) 台 iPhone", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                if receiver.ready {
                    Label("等待刷卡", systemImage: "dot.radiowaves.left.and.right")
                        .foregroundStyle(.secondary)
                } else {
                    Text("等待本地网络连接。请检查 Wi-Fi 和本地网络权限。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("尚未配对 iPhone")
                    .foregroundStyle(.secondary)
            }
            Button {
                showingPairing = true
            } label: {
                Label(receiver.hasPairedDevice ? LocalizedStringResource("管理配对") : LocalizedStringResource("配对 iPhone"),
                      systemImage: "link")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            DisclosureGroup("使用方法") {
                VStack(alignment: .leading, spacing: 12) {
                    Text("1. 在这里生成配对码。")
                    Text("2. 在 Airmai Card 的「设备」页选择 AirmaiDX，输入配对码。")
                    Text("3. 进入游戏刷卡页，用 Airmai Card 读取实体卡或发送已保存的卡片。")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
            }
        }
        .sheet(isPresented: $showingPairing) {
            AirmaiCardPairingView(receiver: receiver)
        }
    }
}
