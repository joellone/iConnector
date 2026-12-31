import SwiftUI
import SwiftData

struct SSHConfigImportView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \SSHKeyItem.createdAt, order: .reverse) private var keys: [SSHKeyItem]

    @State private var configText = ""
    @State private var selectedKeyID: UUID?
    @State private var ptyMode: PTYResolutionMode = .fixed100x40
    @State private var autoCommand = ""

    private var parsedHosts: [ParsedSSHConfigHost] {
        SSHConfigParser.parse(configText)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $configText)
                        .font(.system(size: 13, design: .monospaced))
                        .frame(minHeight: 160)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)

                    Button {
                        if let paste = UIPasteboard.general.string {
                            configText = paste
                        }
                    } label: {
                        Label("从剪贴板粘贴 ~/.ssh/config", systemImage: "doc.on.clipboard")
                            .foregroundStyle(AppTheme.accentGreen)
                    }
                } header: {
                    Text("粘贴 ~/.ssh/config 内容")
                } footer: {
                    Text("支持解析 Host、HostName、User、Port、ServerAliveInterval，将自动跳过 Host * 通配符并继承其默认配置。")
                }

                Section("导入默认项") {
                    Picker("统一绑定私钥", selection: $selectedKeyID) {
                        Text("暂不绑定").tag(UUID?.none)
                        ForEach(keys) { key in
                            Text("\(key.name) (\(key.keyType))").tag(UUID?.some(key.id))
                        }
                    }

                    Picker("默认分辨率锁定", selection: $ptyMode) {
                        ForEach(PTYResolutionMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    TextField("连接后自动命令（可选，如 tmux a）", text: $autoCommand)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(.body, design: .monospaced))
                }

                Section("识别结果（\(parsedHosts.count) 台主机）") {
                    if parsedHosts.isEmpty {
                        Text("粘贴配置后这里会实时预览识别出的主机。")
                            .foregroundStyle(AppTheme.textSecondary)
                    } else {
                        ForEach(parsedHosts) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.alias)
                                    .font(.headline)
                                    .foregroundStyle(AppTheme.textPrimary)
                                Text("\(item.username)@\(item.hostname):\(item.port)  · KeepAlive \(item.keepAliveInterval)s")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(AppTheme.textSecondary)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(AppTheme.background)
            .navigationTitle("导入 SSH Config")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入 (\(parsedHosts.count))") {
                        importAll()
                    }
                    .disabled(parsedHosts.isEmpty)
                    .fontWeight(.semibold)
                    .foregroundStyle(parsedHosts.isEmpty ? AppTheme.textMuted : AppTheme.accentGreen)
                }
            }
            .onAppear {
                if selectedKeyID == nil {
                    selectedKeyID = keys.first?.id
                }
            }
        }
    }

    private func importAll() {
        for item in parsedHosts {
            let host = ServerHost(
                alias: item.alias,
                hostname: item.hostname,
                port: item.port,
                username: item.username,
                authType: .privateKey,
                sshKeyID: selectedKeyID,
                ptyMode: ptyMode,
                autoCommand: autoCommand.trimmingCharacters(in: .whitespacesAndNewlines),
                keepAliveInterval: item.keepAliveInterval
            )
            modelContext.insert(host)
        }
        try? modelContext.save()
        dismiss()
    }
}
