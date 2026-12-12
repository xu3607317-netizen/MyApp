import SwiftUI
import WebKit

// MARK: - 文件查看 / 编辑

struct FileViewerView: View {
    let path: String
    @EnvironmentObject var store: ChatStore

    @State private var text = ""
    @State private var loadError: String?
    @State private var mode = 0            // 0 代码，1 预览/渲染
    @State private var editing = false
    @State private var draft = ""
    @State private var runTarget: RunTarget?
    @State private var saveError: String?

    private var kind: FileKind { FileKind(path: path) }
    private var fileName: String { (path as NSString).lastPathComponent }
    private var fileURL: URL { store.repo.root.appendingPathComponent(path) }

    var body: some View {
        VStack(spacing: 0) {
            if kind.hasPreview && !editing {
                Picker("显示方式", selection: $mode) {
                    Text("代码").tag(0)
                    Text(kind == .svg ? "渲染" : "预览").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            content
        }
        .navigationTitle(fileName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if (kind == .python || kind == .javascript) && !editing {
                    Button { startRun() } label: { Image(systemName: "play.fill") }
                }
                if kind != .image {
                    Button(editing ? "完成" : "编辑") { toggleEdit() }
                }
                Menu {
                    ShareLink(item: fileURL)
                    Button {
                        UIPasteboard.general.string = text
                    } label: { Label("复制内容", systemImage: "doc.on.doc") }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .onAppear {
            load()
            if kind.hasPreview { mode = 1 }
        }
        .onChange(of: store.repoRevision) { _ in
            if !editing { load() }
        }
        .sheet(item: $runTarget) { t in RunView(target: t) }
        .alert("保存失败", isPresented: Binding(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    @ViewBuilder
    private var content: some View {
        if kind == .image {
            ImageFileView(url: fileURL, revision: store.repoRevision)
        } else if let e = loadError {
            Text(e)
                .foregroundColor(.secondary)
                .padding()
            Spacer()
        } else if editing {
            TextEditor(text: $draft)
                .font(.system(size: 13, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 6)
        } else if kind.hasPreview && mode == 1 {
            if kind == .markdown {
                MarkdownPreview(text: text)
            } else {
                PreviewPane(path: path)
            }
        } else {
            ScrollView([.vertical, .horizontal]) {
                Text(text.isEmpty ? "（空文件）" : text)
                    .font(.system(size: 13, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func load() {
        guard kind != .image else { return }
        do {
            text = try store.repo.readText(path)
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func toggleEdit() {
        if editing {
            do {
                try store.repo.writeText(path, draft)
                text = draft
                editing = false
                store.repoRevision += 1
            } catch {
                saveError = error.localizedDescription
            }
        } else {
            draft = text
            editing = true
        }
    }

    private func startRun() {
        let isPy = (kind == .python)
        runTarget = RunTarget(lang: isPy ? .python : .javascript,
                              code: text,
                              title: isPy ? "运行 Python" : "运行 JavaScript")
    }
}

struct ImageFileView: View {
    let url: URL
    let revision: Int

    var body: some View {
        ScrollView {
            if let img = UIImage(contentsOfFile: url.path) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .padding()
            } else {
                Text("无法显示这张图片")
                    .foregroundColor(.secondary)
                    .padding()
            }
        }
    }
}

struct MarkdownPreview: View {
    let text: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(parseBlocks(text)) { b in
                    if b.isCode {
                        CodeBlockView(lang: b.lang, code: b.text)
                    } else {
                        MarkdownText(text: b.text)
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - HTML / SVG 预览（同一仓库内的相对路径 css、js、图片都可以加载）

private let consoleHook = """
(function () {
  function send(t, a) {
    try {
      var s = a.map(function (x) {
        try { return typeof x === 'string' ? x : JSON.stringify(x); } catch (e) { return String(x); }
      }).join(' ');
      window.webkit.messageHandlers.log.postMessage(t + ': ' + s);
    } catch (e) {}
  }
  ['log', 'info', 'warn', 'error'].forEach(function (k) {
    var o = console[k];
    console[k] = function () {
      send(k, Array.prototype.slice.call(arguments));
      o.apply(console, arguments);
    };
  });
  window.addEventListener('error', function (e) {
    if (e.target && e.target !== window && (e.target.src || e.target.href)) {
      send('error', ['资源加载失败: ' + (e.target.src || e.target.href)]);
    } else {
      send('error', [e.message + ' (' + String(e.filename || '').split('/').pop() + ':' + e.lineno + ')']);
    }
  }, true);
  window.addEventListener('unhandledrejection', function (e) {
    send('error', ['Unhandled: ' + ((e.reason && e.reason.message) || e.reason)]);
  });
})();
"""

struct HTMLPreview: UIViewRepresentable {
    let fileURL: URL
    let rootURL: URL
    let reloadToken: Int
    @Binding var logs: [String]

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: consoleHook,
                                       injectionTime: .atDocumentStart,
                                       forMainFrameOnly: false))
        ucc.add(context.coordinator, name: "log")
        config.userContentController = ucc

        let web = WKWebView(frame: .zero, configuration: config)
        web.allowsBackForwardNavigationGestures = true
        context.coordinator.lastToken = reloadToken
        context.coordinator.lastURL = fileURL
        web.loadFileURL(fileURL, allowingReadAccessTo: rootURL)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.lastToken != reloadToken || context.coordinator.lastURL != fileURL {
            context.coordinator.lastToken = reloadToken
            context.coordinator.lastURL = fileURL
            DispatchQueue.main.async { logs = [] }
            web.loadFileURL(fileURL, allowingReadAccessTo: rootURL)
        }
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.configuration.userContentController.removeAllScriptMessageHandlers()
    }

    final class Coordinator: NSObject, WKScriptMessageHandler {
        var parent: HTMLPreview
        var lastToken = -1
        var lastURL: URL?

        init(_ parent: HTMLPreview) { self.parent = parent }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let s = message.body as? String else { return }
            DispatchQueue.main.async {
                self.parent.logs.append(s)
                if self.parent.logs.count > 200 { self.parent.logs.removeFirst() }
            }
        }
    }
}

struct PreviewPane: View {
    let path: String
    @EnvironmentObject var store: ChatStore
    @State private var logs: [String] = []
    @State private var showLogs = false
    @State private var token = 0

    var body: some View {
        let repo = store.repo
        return ZStack(alignment: .bottomTrailing) {
            HTMLPreview(fileURL: repo.root.appendingPathComponent(path),
                        rootURL: repo.root,
                        reloadToken: token + store.repoRevision,
                        logs: $logs)
            HStack(spacing: 8) {
                Button { token += 1 } label: {
                    Image(systemName: "arrow.clockwise")
                        .padding(9)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                Button { showLogs = true } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "terminal")
                        Text(logs.isEmpty ? "控制台" : "控制台 \(logs.count)")
                            .font(.caption)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: Capsule())
                }
            }
            .padding(12)
        }
        .sheet(isPresented: $showLogs) { LogSheet(logs: logs) }
    }
}

struct LogSheet: View {
    let logs: [String]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                if logs.isEmpty {
                    Text("没有控制台输出").foregroundColor(.secondary)
                }
                ForEach(Array(logs.enumerated()), id: \.offset) { _, l in
                    Text(l)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(l.hasPrefix("error") ? .red : .primary)
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("控制台")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}

struct PreviewSheet: View {
    let path: String
    @Environment(\.dismiss) private var dismiss

    private var title: String {
        let n = (path as NSString).lastPathComponent
        return n.hasPrefix(".preview") ? "预览" : n
    }

    var body: some View {
        NavigationView {
            PreviewPane(path: path)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                }
        }
    }
}

// MARK: - 运行输出

struct RunView: View {
    let target: RunTarget
    @EnvironmentObject var store: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var running = true
    @State private var result: RunResult?

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if running {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(target.lang == .python
                                 ? "正在运行（首次需要加载 Python 运行环境，约数秒）"
                                 : "正在运行…")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    if let r = result {
                        if let e = r.error { outputBox("错误", e, isError: true) }
                        if !r.stdout.isEmpty { outputBox("输出", r.stdout, isError: false) }
                        if !r.stderr.isEmpty { outputBox("错误输出", r.stderr, isError: true) }
                        if let v = r.result, !v.isEmpty, v != "None", v != "undefined" {
                            outputBox("返回值", v, isError: false)
                        }
                        if !r.changed.isEmpty {
                            Text("新增或修改的文件：" + r.changed.keys.sorted().joined(separator: ", "))
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                        if !r.deleted.isEmpty {
                            Text("删除的文件：" + r.deleted.sorted().joined(separator: ", "))
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                        if r.error == nil && r.stdout.isEmpty && r.stderr.isEmpty
                            && (r.result ?? "").isEmpty && r.changed.isEmpty {
                            Text("运行完成，没有输出。")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .task { await execute() }
        }
    }

    @MainActor
    private func execute() async {
        let r = await CodeExec.run(target.lang, code: target.code, repo: store.repo, timeout: 30)
        result = r
        running = false
        store.repoRevision += 1
    }

    private func outputBox(_ title: String, _ text: String, isError: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundColor(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(isError ? Color(red: 1.0, green: 0.45, blue: 0.4) : Color(white: 0.92))
                    .textSelection(.enabled)
                    .padding(10)
            }
            .background(Color(white: 0.12))
            .cornerRadius(8)
        }
    }
}
