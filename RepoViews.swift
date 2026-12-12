import SwiftUI

/// 仓库浏览器（作为 sheet 弹出）
struct RepoRootView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            DirView(path: "")
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("关闭") { dismiss() }
                    }
                }
        }
    }
}

/// 从聊天里的工具卡片打开某个文件
struct FileSheet: View {
    let path: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            FileViewerView(path: path)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("关闭") { dismiss() }
                    }
                }
        }
    }
}

struct DirView: View {
    let path: String
    @EnvironmentObject var store: ChatStore
    @State private var entries: [RepoEntry] = []
    @State private var showNewFile = false
    @State private var showNewFolder = false
    @State private var showPicker = false
    @State private var newName = ""
    @State private var errorText: String?

    private var folderTitle: String {
        path.isEmpty ? store.currentRepoName : (path as NSString).lastPathComponent
    }

    var body: some View {
        List {
            if entries.isEmpty {
                Text("这里还没有文件。让 AI 写代码，或点右上角新建。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            ForEach(entries) { e in
                if e.isDir {
                    NavigationLink(destination: DirView(path: e.path)) { row(e) }
                } else {
                    NavigationLink(destination: FileViewerView(path: e.path)) { row(e) }
                }
            }
            .onDelete { offsets in
                for i in offsets { try? store.repo.delete(entries[i].path) }
                store.repoRevision += 1
            }
        }
        .navigationTitle(folderTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        newName = ""
                        showNewFile = true
                    } label: { Label("新建文件", systemImage: "doc.badge.plus") }
                    Button {
                        newName = ""
                        showNewFolder = true
                    } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }
                    if path.isEmpty {
                        Button { showPicker = true } label: {
                            Label("切换仓库", systemImage: "square.stack.3d.up")
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: store.repoRevision) { _ in reload() }
        .onChange(of: store.currentRepoName) { _ in reload() }
        .sheet(isPresented: $showPicker) { RepoPickerView() }
        .alert("新建文件", isPresented: $showNewFile) {
            TextField("文件名，如 index.html", text: $newName)
            Button("创建") { create(isFolder: false) }
            Button("取消", role: .cancel) {}
        }
        .alert("新建文件夹", isPresented: $showNewFolder) {
            TextField("文件夹名", text: $newName)
            Button("创建") { create(isFolder: true) }
            Button("取消", role: .cancel) {}
        }
        .alert("操作失败", isPresented: Binding(
            get: { errorText != nil },
            set: { if !$0 { errorText = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorText ?? "")
        }
    }

    private func row(_ e: RepoEntry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: e.isDir ? "folder" : FileKind(path: e.path).icon)
                .foregroundColor(e.isDir ? .accentColor : .secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(e.name).lineLimit(1)
                if !e.isDir {
                    Text(sizeText(e.size)).font(.caption).foregroundColor(.secondary)
                }
            }
        }
    }

    private func reload() {
        entries = (try? store.repo.entries(in: path)) ?? []
    }

    private func create(isFolder: Bool) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let full = path.isEmpty ? name : path + "/" + name
        do {
            if isFolder {
                try store.repo.createDirectory(full)
            } else if !store.repo.exists(full) {
                try store.repo.writeText(full, "")
            }
            store.repoRevision += 1
        } catch {
            errorText = error.localizedDescription
        }
    }
}

struct RepoPickerView: View {
    @EnvironmentObject var store: ChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var names: [String] = []
    @State private var showNew = false
    @State private var newName = ""
    @State private var errorText: String?

    var body: some View {
        NavigationView {
            List {
                ForEach(names, id: \.self) { n in
                    Button {
                        store.setRepo(n)
                        dismiss()
                    } label: {
                        HStack {
                            Image(systemName: "folder").foregroundColor(.accentColor)
                            Text(n).foregroundColor(.primary)
                            Spacer()
                            if n == store.currentRepoName {
                                Image(systemName: "checkmark").foregroundColor(.accentColor)
                            }
                        }
                    }
                    .swipeActions {
                        if n != defaultRepoName && n != store.currentRepoName {
                            Button(role: .destructive) {
                                RepoStore.delete(n)
                                names = RepoStore.list()
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .navigationTitle("切换仓库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        newName = ""
                        showNew = true
                    } label: { Image(systemName: "plus") }
                }
            }
            .onAppear { names = RepoStore.list() }
            .alert("新建仓库", isPresented: $showNew) {
                TextField("仓库名", text: $newName)
                Button("创建") {
                    do {
                        let n = try RepoStore.create(newName)
                        names = RepoStore.list()
                        store.setRepo(n)
                        dismiss()
                    } catch {
                        errorText = error.localizedDescription
                    }
                }
                Button("取消", role: .cancel) {}
            }
            .alert("操作失败", isPresented: Binding(
                get: { errorText != nil },
                set: { if !$0 { errorText = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(errorText ?? "")
            }
        }
    }
}
