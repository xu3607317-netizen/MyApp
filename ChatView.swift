import SwiftUI

struct MessageView: View {
    let message: ChatMessage

    var body: some View {
        if message.role == "user" {
            HStack {
                Spacer(minLength: 40)
                Text(message.content)
                    .padding(10)
                    .background(Color.accentColor)
                    .foregroundColor(.white)
                    .cornerRadius(16)
                    .textSelection(.enabled)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if let tag = message.tag {
                    Label(tag, systemImage: "sparkles")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
                if !message.reasoning.isEmpty {
                    DisclosureGroup("思考过程") {
                        Text(message.reasoning)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.footnote)
                }
                if message.content.isEmpty && message.reasoning.isEmpty {
                    ProgressView()
                }
                ForEach(parseBlocks(message.content)) { b in
                    if b.isCode {
                        CodeBlockView(lang: b.lang, code: b.text)
                    } else {
                        MarkdownText(text: b.text)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contextMenu {
                Button("复制全文") { UIPasteboard.general.string = message.content }
            }
        }
    }
}

struct ChatView: View {
    @EnvironmentObject var store: ChatStore
    @AppStorage("apiKey") private var apiKey = ""
    @State private var input = ""
    @State private var showSettings = false
    @State private var showHistory = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if store.messages.isEmpty {
                            Text("在设置里填入 API Key 后，就可以开始提问了。\n支持 DeepSeek 等 OpenAI 兼容接口。")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .padding(.top, 40)
                        }
                        ForEach(store.messages) { m in
                            MessageView(message: m).id(m.id)
                        }
                        if store.isGenerating, !store.status.isEmpty {
                            HStack(spacing: 6) {
                                ProgressView()
                                Text(store.status)
                            }
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        }
                        if let e = store.errorText {
                            Text(e).font(.footnote).foregroundColor(.red)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: store.messages.last?.content) { _ in
                    if store.isGenerating { proxy.scrollTo("bottom") }
                }
                .onChange(of: store.messages.count) { _ in
                    withAnimation { proxy.scrollTo("bottom") }
                }
                .onChange(of: store.currentID) { _ in
                    proxy.scrollTo("bottom")
                }
            }
            Divider()
            inputBar
        }
        .navigationTitle(store.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button { showHistory = true } label: { Image(systemName: "list.bullet") }
            }
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button { store.regenerate() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(store.isGenerating || store.messages.isEmpty)
                Button { store.newConversation() } label: { Image(systemName: "square.and.pencil") }
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(isPresented: $showHistory) { HistoryView() }
        .onAppear { if apiKey.isEmpty { showSettings = true } }
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("输入问题…", text: $input, axis: .vertical)
                .lineLimit(1...6)
                .padding(10)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(18)
            Button {
                if store.isGenerating {
                    store.stop()
                } else {
                    store.send(input)
                    input = ""
                }
            } label: {
                Image(systemName: store.isGenerating ? "stop.circle.fill" : "arrow.up.circle.fill")
                    .font(.system(size: 34))
            }
            .disabled(!store.isGenerating &&
                      input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }
}

struct HistoryView: View {
    @EnvironmentObject var store: ChatStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                ForEach(store.conversations.sorted { $0.updatedAt > $1.updatedAt }) { c in
                    Button {
                        store.select(c.id)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(c.title).foregroundColor(.primary)
                                Text(c.updatedAt, style: .date)
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            Spacer()
                            if c.id == store.currentID {
                                Image(systemName: "checkmark").foregroundColor(.accentColor)
                            }
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) { store.delete(c.id) } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle("历史对话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}
