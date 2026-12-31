import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct KeyImportView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    var onImported: ((SSHKeyItem) -> Void)?

    @State private var name = "id_ed25519"
    @State private var privateKeyText = ""
    @State private var passphrase = ""
    @State private var showingFileImporter = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("密钥名称") {
                    TextField("例如：Mac id_ed25519", text: $name)
                        .autocorrectionDisabled()
                }

                Section {
                    HStack(spacing: 14) {
                        Button {
                            showingFileImporter = true
                        } label: {
                            Label("从「文件」导入", systemImage: "folder")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppTheme.accentGreen)
                        }

                        Spacer()

                        Button {
                            if let paste = UIPasteboard.general.string {
                                privateKeyText = paste
                            }
                        } label: {
                            Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppTheme.accentBlue)
                        }
                    }

                    TextEditor(text: $privateKeyText)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 170)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("OpenSSH 私钥内容")
                } footer: {
                    Text("支持 -----BEGIN OPENSSH PRIVATE KEY----- 格式的 Ed25519 / RSA 私钥，导入后仅加密保存在本机 iOS 钥匙串中。")
                }

                Section("私钥口令（如无密码保护请留空）") {
                    SecureField("Passphrase（可选）", text: $passphrase)
                }
            }
            .scrollContentBackground(.hidden)
            .background(AppTheme.background)
            .navigationTitle("导入 SSH 私钥")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("校验并保存") { importKey() }
                        .fontWeight(.semibold)
                        .foregroundStyle(AppTheme.accentGreen)
                }
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: [.data, .plainText, .item],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let content = try String(contentsOf: url, encoding: .utf8)
                        privateKeyText = content
                        let filename = url.lastPathComponent
                        if !filename.isEmpty { name = filename }
                    } catch {
                        errorMessage = "无法读取所选文件：\(error.localizedDescription)"
                    }
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
            .alert("导入失败", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("好的", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func importKey() {
        do {
            let parsed = try SSHKeyService.validateAndParse(
                privateKeyRaw: privateKeyText,
                passphrase: passphrase.isEmpty ? nil : passphrase
            )
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let item = SSHKeyItem(
                name: trimmedName.isEmpty ? "Imported-\(parsed.keyType)" : trimmedName,
                keyType: parsed.keyType,
                publicKeyOpenSSH: parsed.publicKeyOpenSSH,
                fingerprint: parsed.fingerprint,
                hasPassphrase: !passphrase.isEmpty
            )
            try KeychainService.shared.savePrivateKey(parsed.normalizedPrivateKey, keyID: item.id)
            try KeychainService.shared.saveKeyPassphrase(passphrase, keyID: item.id)
            modelContext.insert(item)
            try modelContext.save()
            onImported?(item)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
