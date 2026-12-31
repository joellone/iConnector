import SwiftUI

struct AgentComposerBar: View {
    @Binding var draftText: String
    @Binding var directKeyboardMode: Bool
    let isConnected: Bool

    let onSendPrompt: (String) -> Void
    let onSendRawBytes: ([UInt8]) -> Void
    let onSendTmuxSequence: ([UInt8]) -> Void

    @FocusState private var isComposerFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Divider().overlay(AppTheme.border)

            // 第一行：高频 Agent / tmux 控制键条
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    controlChip("ESC") { onSendRawBytes([0x1B]) }
                    controlChip("Ctrl+C", tint: AppTheme.accentRed) { onSendRawBytes([0x03]) }
                    controlChip("Tab") { onSendRawBytes([0x09]) }
                    controlChip("⇧Tab", tint: AppTheme.accentBlue) { onSendRawBytes(Array("\u{1B}[Z".utf8)) }

                    HStack(spacing: 4) {
                        arrowButton("arrow.up") { onSendRawBytes(Array("\u{1B}[A".utf8)) }
                        arrowButton("arrow.down") { onSendRawBytes(Array("\u{1B}[B".utf8)) }
                        arrowButton("arrow.left") { onSendRawBytes(Array("\u{1B}[D".utf8)) }
                        arrowButton("arrow.right") { onSendRawBytes(Array("\u{1B}[C".utf8)) }
                    }

                    Menu {
                        Button("tmux 翻页模式 (Ctrl+B [)") {
                            onSendTmuxSequence([0x02, UInt8(ascii: "[")])
                        }
                        Button("退出翻页模式 (q)") {
                            onSendRawBytes([UInt8(ascii: "q")])
                        }
                        Divider()
                        Button("下一个窗口 (Ctrl+B n)") {
                            onSendTmuxSequence([0x02, UInt8(ascii: "n")])
                        }
                        Button("上一个窗口 (Ctrl+B p)") {
                            onSendTmuxSequence([0x02, UInt8(ascii: "p")])
                        }
                        Button("新建窗口 (Ctrl+B c)") {
                            onSendTmuxSequence([0x02, UInt8(ascii: "c")])
                        }
                        Button("面板全屏切换 (Ctrl+B z)") {
                            onSendTmuxSequence([0x02, UInt8(ascii: "z")])
                        }
                        Divider()
                        Button("分离会话 (Ctrl+B d)") {
                            onSendTmuxSequence([0x02, UInt8(ascii: "d")])
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "rectangle.split.2x1")
                                .font(.system(size: 11, weight: .semibold))
                            Text("tmux")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        }
                        .foregroundStyle(AppTheme.accentAmber)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(AppTheme.accentAmber.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    controlChip("⌫") { onSendRawBytes([0x7F]) }
                    controlChip("Ctrl+D") { onSendRawBytes([0x04]) }
                    controlChip("Ctrl+L") { onSendRawBytes([0x0C]) }
                    controlChip("Enter", tint: AppTheme.accentGreen) { onSendRawBytes([0x0D]) }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            }
            .background(AppTheme.surface)

            // 第二行：原生 iOS 中文/语音多行输入栏（对话模式时显示）
            if !directKeyboardMode {
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("输入中文 / 语音听写发给 Agent…", text: $draftText, axis: .vertical)
                        .lineLimit(1...5)
                        .font(.system(size: 15))
                        .foregroundStyle(AppTheme.textPrimary)
                        .focused($isComposerFocused)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(isComposerFocused ? AppTheme.accentGreen.opacity(0.65) : AppTheme.border, lineWidth: 1)
                        )

                    Button {
                        sendCurrentDraft()
                    } label: {
                        Image(systemName: draftText.isEmpty ? "return" : "arrow.up")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(isConnected ? Color.black : AppTheme.textMuted)
                            .frame(width: 38, height: 38)
                            .background(
                                isConnected ? AppTheme.accentGreen : AppTheme.surfaceElevated,
                                in: Circle()
                            )
                    }
                    .disabled(!isConnected)
                    .accessibilityLabel(draftText.isEmpty ? "发送回车" : "发送文本")
                }
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 8)
                .background(AppTheme.surface)
            }
        }
    }

    private func sendCurrentDraft() {
        let text = draftText
        draftText = ""
        onSendPrompt(text)
    }

    private func controlChip(_ title: String, tint: Color = AppTheme.textPrimary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(AppTheme.border, lineWidth: 0.8)
                )
        }
        .buttonStyle(.plain)
    }

    private func arrowButton(_ systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(AppTheme.textPrimary)
                .frame(width: 30, height: 28)
                .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(AppTheme.border, lineWidth: 0.8)
                )
        }
        .buttonStyle(.plain)
    }
}
