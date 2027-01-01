import SwiftUI

struct AgentComposerBar: View {
    @Binding var draftText: String
    @Binding var directKeyboardMode: Bool
    let isConnected: Bool
    let isReconnecting: Bool
    let pendingPromptCount: Int
    let tmuxPrefix: TmuxPrefixKey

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

                    // 一键无前缀切窗口（适配 Alt+L 上一窗口 / Alt+R 下一窗口）
                    HStack(spacing: 4) {
                        controlChip("‹窗", tint: AppTheme.accentAmber) {
                            sendPreviousWindow()
                        }
                        controlChip("窗›", tint: AppTheme.accentAmber) {
                            sendNextWindow()
                        }
                    }

                    Menu {
                        Section("窗口管理（\(tmuxPrefix.label) / Alt 快捷）") {
                            Button("上一个窗口 (\(tmuxPrefix == .ctrlD ? "Alt+L" : "\(tmuxPrefix.label) p"))") {
                                sendPreviousWindow()
                            }
                            Button("下一个窗口 (\(tmuxPrefix == .ctrlD ? "Alt+R" : "\(tmuxPrefix.label) n"))") {
                                sendNextWindow()
                            }
                            Button("新建窗口 (\(tmuxPrefix == .ctrlD ? "Alt+C" : "\(tmuxPrefix.label) c"))") {
                                sendNewWindow()
                            }
                        }

                        Section("翻页与面板（前缀 \(tmuxPrefix.label)）") {
                            Button("进入翻页模式 (\(tmuxPrefix.label) [)") {
                                onSendTmuxSequence([tmuxPrefix.byte, UInt8(ascii: "[")])
                            }
                            Button("退出翻页模式 (q)") {
                                onSendRawBytes([UInt8(ascii: "q")])
                            }
                            Button("面板全屏切换 (\(tmuxPrefix.label) z)") {
                                onSendTmuxSequence([tmuxPrefix.byte, UInt8(ascii: "z")])
                            }
                            Button("左右分屏 (\(tmuxPrefix.label) %)") {
                                onSendTmuxSequence([tmuxPrefix.byte, UInt8(ascii: "%")])
                            }
                            Button("上下分屏 (\(tmuxPrefix.label) \")") {
                                onSendTmuxSequence([tmuxPrefix.byte, UInt8(ascii: "\"")])
                            }
                        }

                        Section("会话控制") {
                            Button("分离会话 (\(tmuxPrefix.label) d)") {
                                onSendTmuxSequence([tmuxPrefix.byte, UInt8(ascii: "d")])
                            }
                            Button("发送字面 Ctrl+D (EOF)") {
                                if tmuxPrefix == .ctrlD {
                                    // tmux.conf: bind C-d send-prefix
                                    onSendTmuxSequence([0x04, 0x04])
                                } else {
                                    onSendRawBytes([0x04])
                                }
                            }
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
                    TextField(
                        isReconnecting ? "重连中，输入后将自动发送…" : "输入中文 / 语音听写发给 Agent…",
                        text: $draftText,
                        axis: .vertical
                    )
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
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: draftText.isEmpty ? "return" : "arrow.up")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle((isConnected || isReconnecting) ? Color.black : AppTheme.textMuted)
                                .frame(width: 38, height: 38)
                                .background(
                                    isConnected
                                        ? AppTheme.accentGreen
                                        : (isReconnecting ? AppTheme.accentAmber : AppTheme.surfaceElevated),
                                    in: Circle()
                                )
                            if pendingPromptCount > 0 {
                                Text("\(pendingPromptCount)")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(AppTheme.accentBlue, in: Capsule())
                                    .offset(x: 4, y: -4)
                            }
                        }
                    }
                    .accessibilityLabel(draftText.isEmpty ? "发送回车" : "发送文本")
                }
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 8)
                .background(AppTheme.surface)
            }
        }
    }

    private func sendPreviousWindow() {
        if tmuxPrefix == .ctrlD {
            // bind -n M-l previous-window
            onSendTmuxSequence([0x1B, UInt8(ascii: "l")])
        } else {
            onSendTmuxSequence([tmuxPrefix.byte, UInt8(ascii: "p")])
        }
    }

    private func sendNextWindow() {
        if tmuxPrefix == .ctrlD {
            // bind -n M-r next-window
            onSendTmuxSequence([0x1B, UInt8(ascii: "r")])
        } else {
            onSendTmuxSequence([tmuxPrefix.byte, UInt8(ascii: "n")])
        }
    }

    private func sendNewWindow() {
        if tmuxPrefix == .ctrlD {
            // bind -n M-c new-window
            onSendTmuxSequence([0x1B, UInt8(ascii: "c")])
        } else {
            onSendTmuxSequence([tmuxPrefix.byte, UInt8(ascii: "c")])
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
