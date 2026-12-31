import SwiftUI
import SwiftData

struct KeyManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \SSHKeyItem.createdAt, order: .reverse) private var keys: [SSHKeyItem]

    @State private var showingImport = false
    @State private var showingGenerateAlert = false
    @State private var newKeyName = "iConnector-Ed25519"
    @State private var copiedKeyID: UUID?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            ZStack {
                AppTheme.background.ignoresSafeArea()

                if keys.isEmpty {
                    VStack(spacing: 16) {
                        Image(systemName: "key.viewfinder")
                            .font(.system(size: 44))
                            .foregroundStyle(AppTheme.accentGreen)
                        Text("还没有 SSH 私钥")
                            .font(.headline)
                            .foregroundStyle(AppTheme.textPrimary)
                        Text("你可以导入电脑上的 ~/.ssh/id_ed25519，\n或直接生成一把新 Ed25519 密钥并复制公钥到服务器。")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.textSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)

                        HStack(spacing: 12) {
                            Button {
                                showingImport = true
                            } label: {
                                Label("导入私钥", systemImage: "square.and.arrow.down")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 11)
                                    .background(AppTheme.accentGreen, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .foregroundStyle(.black)
                            }

                            Button {
                                newKeyName = "iConnector-Ed25519"
                                showingGenerateAlert = true
                            } label: {
                                Label("生成新密钥", systemImage: "sparkles")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 11)
                                    .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .foregroundStyle(AppTheme.textPrimary)
                            }
                        }
                        .padding(.top, 6)
                    }
                } else {
                    List {
                        ForEach(keys) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(item.name)
                                        .font(.headline)
                                        .foregroundStyle(AppTheme.textPrimary)
                                    Spacer()
                                    BadgePill(item.keyType, tint: AppTheme.accentGreen)
                                }

                                if !item.fingerprint.isEmpty {
                                    Text(item.fingerprint)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(AppTheme.textSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }

                                if !item.publicKeyOpenSSH.isEmpty {
                                    Button {
                                        UIPasteboard.general.string = item.publicKeyOpenSSH
                                        copiedKeyID = item.id
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                            if copiedKeyID == item.id { copiedKeyID = nil }
                                        }
                                    } label: {
                                        Label(
                                            copiedKeyID == item.id ? "已复制公钥（可粘贴到 authorized_keys）" : "复制 OpenSSH 公钥",
                                            systemImage: copiedKeyID == item.id ? "checkmark.circle.fill" : "doc.on.doc"
                                        )
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(copiedKeyID == item.id ? AppTheme.accentGreen : AppTheme.accentBlue)
                                    }
                                    .buttonStyle(.plain)
                                    .padding(.top, 2)
                                }
                            }
                            .padding(.vertical, 4)
                            .listRowBackground(AppTheme.surface)
                        }
                        .onDelete(perform: deleteKeys)
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("SSH 私钥库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showingImport = true
                        } label: {
                            Label("导入已有私钥（文件/粘贴）", systemImage: "square.and.arrow.down")
                        }
                        Button {
                            newKeyName = "iConnector-Ed25519"
                            showingGenerateAlert = true
                        } label: {
                            Label("一键生成 Ed25519 新密钥", systemImage: "sparkles")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .fontWeight(.semibold)
                            .foregroundStyle(AppTheme.accentGreen)
                    }
                }
            }
            .sheet(isPresented: $showingImport) {
                KeyImportView()
            }
            .alert("生成 Ed25519 密钥", isPresented: $showingGenerateAlert) {
                TextField("密钥名称", text: $newKeyName)
                Button("取消", role: .cancel) {}
                Button("生成") { generateKey() }
            } message: {
                Text("私钥会安全保存在本机系统钥匙串中，生成后请复制公钥添加到服务器 ~/.ssh/authorized_keys。")
            }
            .alert("操作失败", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("好的", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func generateKey() {
        let name = newKeyName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = name.isEmpty ? "iConnector-Ed25519" : name
        let generated = SSHKeyService.generateEd25519Key(comment: finalName)

        let item = SSHKeyItem(
            name: finalName,
            keyType: "ED25519",
            publicKeyOpenSSH: generated.publicKeyOpenSSH,
            fingerprint: generated.fingerprint,
            hasPassphrase: false
        )
        do {
            try KeychainService.shared.savePrivateKey(generated.privateKeyOpenSSH, keyID: item.id)
            modelContext.insert(item)
            try modelContext.save()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteKeys(at offsets: IndexSet) {
        for index in offsets {
            let item = keys[index]
            KeychainService.shared.deleteKeySecrets(keyID: item.id)
            modelContext.delete(item)
        }
        try? modelContext.save()
    }
}
