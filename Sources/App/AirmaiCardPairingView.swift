import SwiftUI

struct AirmaiCardPairingView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var receiver: AirmaiCardReceiver
    var inGame = false
    @State private var confirmingRemoval = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label("配对 iPhone", systemImage: "iphone.radiowaves.left.and.right")
                    Text("在 Airmai Card 的「设备」页选择这台设备，输入下方配对码。两台设备需连接同一个 Wi-Fi。")
                        .foregroundStyle(.secondary)
                }
                Section {
                    if let code = receiver.code, receiver.ready {
                        Text(verbatim: code)
                            .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                            .accessibilityLabel(Text("配对码"))
                            .accessibilityValue(code.map(String.init).joined(separator: " "))
                        Text("配对码两分钟内有效，且只能使用一次。")
                            .foregroundStyle(.secondary)
                    }
                    Button(receiver.code == nil ? LocalizedStringKey("生成配对码") : LocalizedStringKey("生成新配对码"), systemImage: "link", action: receiver.generateCode)
                    if receiver.code != nil && !receiver.ready && !receiver.failed {
                        ProgressView("正在准备配对…")
                    }
                    if receiver.failed {
                        Label("无法开启连接。请在系统设置中允许 AirmaiDX 使用本地网络，然后重试。", systemImage: "wifi.exclamationmark")
                            .foregroundStyle(.secondary)
                    }
                }
                if receiver.hasPairedDevice {
                    Section {
                        Label("已配对 \(receiver.pairedCount) 台 iPhone", systemImage: "checkmark.circle")
                        Button("移除 iPhone 配对", systemImage: "link.badge.minus", role: .destructive) { confirmingRemoval = true }
                    }
                }
                if inGame {
                    Section {
                        Text("保持游戏停在刷卡页。在 Airmai Card 中读取实体卡，或发送已保存的卡片。")
                    }
                }
            }
            .navigationTitle("设备配对")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .confirmationDialog("移除所有 iPhone 配对？", isPresented: $confirmingRemoval, titleVisibility: .visible) {
                Button("移除配对", role: .destructive, action: receiver.revokeAll)
            }
        }
    }
}
