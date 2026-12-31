import SwiftUI
import SwiftData

struct HostEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \SSHKeyItem.createdAt, order: .reverse) private var keys: [SSHKeyItem]

    let existingHost: ServerHost?

    @State private var alias: String = ""
    @State private var hostname: String = ""
    @State private var portText: String = "22"
    @State private var username: String = ""
    @State private var authType: SSHAuthType = .privateKey
    @State private var selectedKeyID: UUID?
    @State private var password: String = ""
    @State private var ptyMode: PTYResolutionMode = .fixed100x40
    @State private var fixedCols: Int = 100
    @State private var fixedRows: Int = 40
    @State private var autoCommand: String = ""
    @State private var tmuxPrefix: TmuxPrefixKey = .ctrlD
    @State private var keepAliveInterval: Int = 30
    @State private var themeID: String = TerminalTheme.termiusDark.id
    @State private var fontSize: Double = 12
    @State private var notes: String = ""

    @State private var showingKeyImport = false
    @State private var errorMessage: String?

    init(host: ServerHost?) {
        self.existingHost = host
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("服务器连接（Tailscale / SSH）") {
                    TextField("别名（例如 dev-server）", text: $alias)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)

                    TextField("Host / Tailscale IP（例如 100.64.0.10）", text: $hostname)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)

                    HStack {
                        Text("端口")
                        Spacer()
                        TextField("22", text: $portText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 80)
                    }

                    TextField("用户名（例如 ubuntu）", text: $username)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }

                Section("身份认证") {
                    Picker("认证方式", selection: $authType) {
                        ForEach(SSHAuthType.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    if authType == .privateKey {
                        if keys.isEmpty {
                            Button {
                                showingKeyImport = true
                            } label: {
                                Label("暂无私钥，点击导入或生成 Ed25519 私钥", systemImage: "key.fill")
                                    .foregroundStyle(AppTheme.accentGreen)
                            }
                        } else {
                            Picker("选择私钥", selection: $selectedKeyID) {
                                Text("请选择私钥").tag(UUID?.none)
                                ForEach(keys) { key in
                                    Text("\(key.name) (\(key.keyType))").tag(UUID?.some(key.id))
                                }
                            }
                            Button {
                                showingKeyImport = true
                            } label: {
                                Label("导入新私钥", systemImage: "plus.circle")
                                    .font(.subheadline)
                            }
                        }
                    } else {
                        SecureField("SSH 登录密码（存入系统钥匙串）", text: $password)
                    }
                }

                Section {
                    Picker("分辨率策略", selection: $ptyMode) {
                        ForEach(PTYResolutionMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    if ptyMode == .customFixed {
                        Stepper("列宽 (Cols): \(fixedCols)", value: $fixedCols, in: 50...220, step: 5)
                        Stepper("行数 (Rows): \(fixedRows)", value: $fixedRows, in: 20...80, step: 2)
                    }
                } header: {
                    Text("防刷屏分辨率锁定（Antigravity / tmux 推荐）")
                } footer: {
                    Text("锁定固定分辨率后，弹出键盘或断线重连都不会向服务器发送窗口尺寸变化信号（SIGWINCH），避免 Agent 反复刷新历史输出。双指可缩放终端视野。")
                }

                Section {
                    Picker("tmux 前缀键", selection: $tmuxPrefix) {
                        ForEach(TmuxPrefixKey.allCases) { key in
                            Text(key.label).tag(key)
                        }
                    }
                    .pickerStyle(.segmented)

                    TextField("例如：tmux attach || tmux new", text: $autoCommand)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(.body, design: .monospaced))

                    HStack(spacing: 8) {
                        quickAutoCmdChip("tmux a")
                        quickAutoCmdChip("tmux attach || tmux new")
                        quickAutoCmdChip("清空", value: "")
                    }
                } header: {
                    Text("tmux 与启动命令（可选）")
                }

                Section("终端外观与保活") {
                    Picker("配色主题", selection: $themeID) {
                        ForEach(TerminalTheme.all) { theme in
                            Text(theme.name).tag(theme.id)
                        }
                    }

                    HStack {
                        Text("字号：\(Int(fontSize)) pt")
                        Spacer()
                        Slider(value: $fontSize, in: 9...18, step: 1)
                            .frame(width: 160)
                    }

                    Stepper("TCP KeepAlive：\(keepAliveInterval) 秒", value: $keepAliveInterval, in: 10...120, step: 10)

                    TextField("备注（可选）", text: $notes)
                }
            }
            .scrollContentBackground(.hidden)
            .background(AppTheme.background)
            .navigationTitle(existingHost == nil ? "新增主机" : "编辑主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { saveHost() }
                        .fontWeight(.semibold)
                        .foregroundStyle(AppTheme.accentGreen)
                }
            }
            .onAppear(perform: loadInitialValues)
            .sheet(isPresented: $showingKeyImport) {
                KeyImportView { createdKey in
                    selectedKeyID = createdKey.id
                }
            }
            .alert("无法保存", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("好的", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func quickAutoCmdChip(_ title: String, value: String? = nil) -> some View {
        Button {
            autoCommand = value ?? title
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(AppTheme.surfaceElevated, in: Capsule())
                .foregroundStyle(AppTheme.accentGreen)
        }
        .buttonStyle(.plain)
    }

    private func loadInitialValues() {
        if let host = existingHost {
            alias = host.alias
            hostname = host.hostname
            portText = String(host.port)
            username = host.username
            authType = host.authType
            selectedKeyID = host.sshKeyID
            ptyMode = host.ptyMode
            fixedCols = host.fixedCols
            fixedRows = host.fixedRows
            autoCommand = host.autoCommand
            tmuxPrefix = host.tmuxPrefix
            keepAliveInterval = host.keepAliveInterval
            themeID = host.themeID
            fontSize = host.fontSize
            notes = host.notes
            password = KeychainService.shared.loadHostPassword(hostID: host.id) ?? ""
        } else if selectedKeyID == nil {
            selectedKeyID = keys.first?.id
        }
    }

    private func saveHost() {
        let trimmedHost = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = Int(portText.trimmingCharacters(in: .whitespaces)) ?? 22

        guard !trimmedHost.isEmpty else {
            errorMessage = "请填写服务器地址或 Tailscale IP。"
            return
        }
        guard !trimmedUser.isEmpty else {
            errorMessage = "请填写登录用户名。"
            return
        }
        guard (1...65535).contains(port) else {
            errorMessage = "端口号必须在 1 到 65535 之间。"
            return
        }
        if authType == .privateKey && selectedKeyID == nil {
            errorMessage = "请选择一把 SSH 私钥，或先导入新私钥。"
            return
        }

        let finalAlias = trimmedAlias.isEmpty ? trimmedHost : trimmedAlias

        do {
            if let host = existingHost {
                host.alias = finalAlias
                host.hostname = trimmedHost
                host.port = port
                host.username = trimmedUser
                host.authType = authType
                host.sshKeyID = authType == .privateKey ? selectedKeyID : nil
                host.ptyMode = ptyMode
                host.fixedCols = fixedCols
                host.fixedRows = fixedRows
                host.autoCommand = autoCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                host.tmuxPrefix = tmuxPrefix
                host.keepAliveInterval = keepAliveInterval
                host.themeID = themeID
                host.fontSize = fontSize
                host.notes = notes
                if authType == .password {
                    try KeychainService.shared.saveHostPassword(password, hostID: host.id)
                }
            } else {
                let newHost = ServerHost(
                    alias: finalAlias,
                    hostname: trimmedHost,
                    port: port,
                    username: trimmedUser,
                    authType: authType,
                    sshKeyID: authType == .privateKey ? selectedKeyID : nil,
                    ptyMode: ptyMode,
                    fixedCols: fixedCols,
                    fixedRows: fixedRows,
                    autoCommand: autoCommand.trimmingCharacters(in: .whitespacesAndNewlines),
                    tmuxPrefix: tmuxPrefix,
                    keepAliveInterval: keepAliveInterval,
                    themeID: themeID,
                    fontSize: fontSize,
                    notes: notes
                )
                modelContext.insert(newHost)
                if authType == .password {
                    try KeychainService.shared.saveHostPassword(password, hostID: newHost.id)
                }
            }
            try modelContext.save()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
