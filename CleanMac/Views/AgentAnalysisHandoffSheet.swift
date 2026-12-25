import SwiftUI
import AppKit

struct AgentAnalysisHandoffSheet: View {
    let handoff: AgentAnalysisHandoff
    let dismiss: () -> Void
    @State private var text: String
    @State private var copyStatus = ""

    init(handoff: AgentAnalysisHandoff, dismiss: @escaping () -> Void) {
        self.handoff = handoff
        self.dismiss = dismiss
        _text = State(initialValue: handoff.prompt)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("分享给 Agent", systemImage: "doc.on.clipboard")
                .font(.title2.bold())
            Text("请检查文本中的本机路径。复制后，可将文本粘贴到能读取本机文件的 Agent 对话框。")
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(10)
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
                .accessibilityLabel("Agent 分析文本")
                .onChange(of: text) { _, _ in copyStatus = "" }
            if !copyStatus.isEmpty {
                Text(copyStatus).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("打开概述文件夹", systemImage: "folder") { NSWorkspace.shared.open(handoff.artifactDirectory) }
                Spacer()
                Button("关闭", action: dismiss).keyboardShortcut(.cancelAction)
                Button("复制文本", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    copyStatus = NSPasteboard.general.setString(text, forType: .string)
                        ? "已复制到剪贴板" : "复制失败，请选择文本后手动复制。"
                }
                .buttonStyle(.borderedProminent)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut("c", modifiers: [.command, .shift])
            }
        }
        .padding(24)
        .frame(minWidth: 620, minHeight: 480)
    }
}
