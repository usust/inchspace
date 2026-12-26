import AppKit
import Darwin
import Observation
import SwiftUI

@MainActor @Observable final class MacCloudBrowserModel {
    typealias Send = @MainActor (MacFileRequest) async throws -> MacFileReply
    let share: MacCloudShare
    private let send: Send
    private var operation: Task<Void, Never>?
    private(set) var path: [String] = []
    private(set) var entries: [MacFileEntry] = []
    private(set) var hasListing = false
    private(set) var progress: String?
    private(set) var error: String?
    private(set) var success: String?
    var selection: String?

    init(share: MacCloudShare, send: @escaping Send) {
        self.share = share
        self.send = send
    }

    var selected: MacFileEntry? { entries.first { $0.id == selection } }
    var busy: Bool { progress != nil }
    var canWrite: Bool { share.writable && hasListing && !busy }

    func close() {
        operation?.cancel()
        operation = nil
        progress = nil
    }

    private func run(_ label: String, perform: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        progress = label
        error = nil
        success = nil
        operation = Task {
            do {
                try Task.checkCancellation()
                try await perform()
            } catch {
                guard !Task.isCancelled else { return }
                self.error = (error as? MacLinkError)?.message ?? "连接中断，请刷新目录核对结果。"
            }
            if !Task.isCancelled { progress = nil; operation = nil }
        }
    }

    private func request(_ command: MacFileRequest) async throws -> MacFileReply {
        try Task.checkCancellation()
        let result: MacFileReply
        do {
            result = try await send(command)
        } catch let error as MacLinkError where error.code == .operationNotExecuted {
            result = try await send(command)
        }
        try Task.checkCancellation()
        if let reason = result.error { throw MacLinkError(String(reason.prefix(240))) }
        return result
    }

    func refresh() { run("正在读取文件夹…") { try await self.load(self.path) } }
    func up() {
        guard !path.isEmpty else { return }
        run("正在返回上一级…") { try await self.load(Array(self.path.dropLast())) }
    }

    func open(_ entry: MacFileEntry) {
        guard entry.directory, entries.contains(entry) else { return }
        run("正在打开文件夹…") { try await self.load(self.path + [entry.name]) }
    }

    private func load(_ folder: [String]) async throws {
        selection = nil
        entries = []
        hasListing = false
        path = folder
        let reply = try await request(.init(action: .list, shareID: share.id, path: path))
        var names = Set<String>()
        guard reply.entries.count <= 4096, reply.entries.allSatisfy({
            MacSharedDirectory.validName($0.name) && names.insert($0.name).inserted && !$0.revision.isEmpty && $0.size >= 0
        }) else { throw MacLinkError("对方返回的文件列表无效，请刷新。") }
        entries = reply.entries.sorted {
            $0.directory != $1.directory ? $0.directory : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        hasListing = true
    }

    func createFolder(_ name: String) {
        change(.init(action: .createFolder, shareID: share.id, path: path, name: name), label: "正在新建文件夹…")
    }

    func rename(_ entry: MacFileEntry, to name: String) {
        guard entries.contains(entry) else { return }
        change(.init(action: .rename, shareID: share.id, path: path + [entry.name], name: name, revision: entry.revision),
               label: "正在重命名…")
    }

    func delete(_ entry: MacFileEntry) {
        guard entries.contains(entry) else { return }
        change(.init(action: .delete, shareID: share.id, path: path + [entry.name], revision: entry.revision),
               label: "正在删除…")
    }

    func upload(_ url: URL) {
        change(.init(action: .upload, shareID: share.id, path: path, name: url.lastPathComponent),
               label: "正在上传文件…", source: url)
    }

    private func change(_ command: MacFileRequest, label: String, source: URL? = nil) {
        guard canWrite else { return }
        run(label) {
            if let name = command.name {
                guard MacSharedDirectory.validName(name) else { throw MacLinkError("名称无效，请使用不含路径的普通文件名。") }
                guard !self.entries.contains(where: { $0.name == name }) else { throw MacLinkError("这里已有同名项目，请换一个名称。") }
            }
            var outgoing = command
            outgoing.operationID = UUID()
            let access = source?.startAccessingSecurityScopedResource() == true
            defer { if access { source?.stopAccessingSecurityScopedResource() } }
            var large: MacChunkSource?
            if let source {
                large = try await MacChunkSource.openIfLarge(source)
                if large == nil { outgoing.data = try await Self.readUpload(source) }
            }
            // A query can prove completion or the committed chunk offset. If neither
            // is known, keep the listing empty until a refresh proves the final state.
            self.hasListing = false
            self.selection = nil
            self.entries = []
            do {
                if let large { try await self.uploadChunks(large, outgoing) }
                else { _ = try await self.request(outgoing) }
            }
            catch {
                let reason = (error as? MacLinkError)?.message ?? "没有收到对方的确认。"
                throw MacLinkError(reason + " 请刷新目录核对结果。")
            }
            self.progress = "操作已完成，正在刷新…"
            do { try await self.load(self.path) }
            catch { throw MacLinkError("操作已完成。未能读取新列表，请刷新目录。") }
        }
    }

    private func transferProgress(_ label: String, offset: Int64, total: Int64) {
        let amount = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        progress = "\(label) · \(offset * 100 / total)% · 共 \(amount)"
    }

    private func uploadChunks(_ file: MacChunkSource, _ command: MacFileRequest) async throws {
        var outgoing = command
        outgoing.chunk = MacFileChunk(offset: 0, total: file.total, digest: file.digest)
        let initial = try await request(outgoing)
        guard var offset = initial.received, (0...file.total).contains(offset) else { throw MacFileChunk.failure }
        while offset < file.total {
            transferProgress("正在上传", offset: offset, total: file.total)
            let part = MacFileChunk(offset: offset, total: file.total, digest: file.digest)
            let (data, checksum) = try await file.part(part)
            outgoing.chunk = part
            outgoing.data = data
            outgoing.checksum = checksum
            let reply = try await request(outgoing)
            let expected = offset + Int64(data.count)
            guard let received = reply.received, received >= expected, received <= file.total else {
                throw MacFileChunk.failure
            }
            offset = received
        }
    }

    private func downloadChunks(_ entry: MacFileEntry, into destination: MacCloudDownload,
                                operationID: UUID) async throws {
        guard let digest = Data(base64Encoded: entry.revision) else { throw MacFileChunk.failure }
        let probe = MacFileChunk(offset: 0, total: entry.size, digest: digest)
        var offset = try await destination.part(probe, data: nil, checksum: nil, shareID: share.id)
        while offset < entry.size {
            transferProgress("正在下载", offset: offset, total: entry.size)
            let part = MacFileChunk(offset: offset, total: entry.size, digest: digest)
            let reply = try await request(.init(action: .download, shareID: share.id,
                                               path: path + [entry.name], revision: entry.revision, chunk: part,
                                               operationID: operationID))
            guard let bytes = reply.data else { throw MacFileChunk.failure }
            offset = try await destination.part(part, data: bytes, checksum: reply.checksum, shareID: share.id)
        }
    }

    @concurrent private static func readUpload(_ url: URL) async throws -> Data {
        do { return try LocalFileSnapshot.read(url, maximumSize: MacFileRequest.maxBytes) }
        catch LocalFileSnapshot.Failure.oversized { throw MacLinkError("单个文件不能超过 32 MiB。") }
        catch { throw MacLinkError("无法读取文件，请选择已下载到本机且可读取的普通文件。") }
    }

    func download(_ entry: MacFileEntry, to url: URL) {
        guard !entry.directory, entries.contains(entry) else { return }
        run("正在下载文件…") {
            guard entry.size <= MacFileChunk.maximum else { throw MacFileChunk.oversized }
            let granted = url.startAccessingSecurityScopedResource()
            defer { if granted { url.stopAccessingSecurityScopedResource() } }
            let destination = try MacCloudDownload(url)
            if entry.size > MacFileRequest.maxBytes {
                try await self.downloadChunks(entry, into: destination, operationID: UUID())
            } else {
                let reply = try await self.request(.init(action: .download, shareID: self.share.id,
                                                          path: self.path + [entry.name], revision: entry.revision,
                                                          operationID: UUID()))
                guard let data = reply.data, data.count == entry.size else { throw MacLinkError("文件大小与列表不一致，请刷新后再下载。") }
                try await destination.save(data)
            }
            try Task.checkCancellation()
            self.success = "已保存到本机 · \(url.lastPathComponent)"
        }
    }
}

/// Pin the user's chosen directory before waiting for a reply. Neither the peer's
/// file name nor a later change to a parent symlink determines where bytes land.
private nonisolated struct MacCloudDownload: Sendable {
    private let folder: FileHandle
    private let name: String
    private let failure = MacLinkError("无法保存，请选择可写位置和未使用的文件名。")

    init(_ url: URL) throws {
        name = url.lastPathComponent
        guard url.isFileURL, [nil, "", "localhost"].contains(url.host), MacSharedDirectory.validName(name) else { throw failure }
        let path = url.deletingLastPathComponent().path
        let physicalPath = ["/var/", "/tmp/", "/etc/"].contains(where: path.hasPrefix) ? "/private/" + path.dropFirst() : path
        let fd = Darwin.open(physicalPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw failure }
        folder = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == -1, errno == ENOENT else { throw failure }
    }

    @concurrent func part(_ chunk: MacFileChunk, data: Data?, checksum: Data?, shareID: UUID) async throws -> Int64 {
        try Task.checkCancellation()
        let offset = try chunk.accept(data, checksum: checksum, in: folder.fileDescriptor, name: name,
                                      shareID: shareID, checkLocation: { try Task.checkCancellation() })
        if offset == chunk.total {
            _ = MacFileChunk.finishPublication(in: folder.fileDescriptor, name: name, shareID: shareID,
                                               total: chunk.total, digest: chunk.digest)
        }
        return offset
    }

    @concurrent func save(_ data: Data) async throws {
        try Task.checkCancellation()
        let fd = folder.fileDescriptor
        defer { try? folder.close() }
        let staging = ".inchspace-\(UUID().uuidString)"
        let file = openat(fd, staging, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw failure }
        let output = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var committed = false
        defer { if !committed { unlinkat(fd, staging, 0) } }
        do {
            try output.write(contentsOf: data)
            try output.close()
        } catch { throw failure }
        try Task.checkCancellation()
        guard renameatx_np(fd, staging, fd, name, UInt32(RENAME_EXCL)) == 0 else { throw failure }
        committed = true
    }
}

struct MacCloudBrowser: View {
    let peerName: String
    @State private var model: MacCloudBrowserModel
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var renaming: MacFileEntry?
    @State private var proposedName = ""
    @State private var removing: MacFileEntry?

    init(peerName: String, share: MacCloudShare, send: @escaping MacCloudBrowserModel.Send) {
        self.peerName = peerName
        _model = State(initialValue: MacCloudBrowserModel(share: share, send: send))
    }

    private var location: String { ([model.share.name] + model.path).joined(separator: " / ") }

    var body: some View {
        AppEditorSheet("共享文件", subtitle: peerName, width: AppTokens.formWidth, tool: .macLink) {
            VStack(spacing: AppTokens.rowGap) {
                toolbar.disabled(model.busy)
                if let error = model.error {
                    AppBanner(error, severity: .error).lineLimit(3).help(error)
                } else if let success = model.success {
                    AppBanner(success, severity: .success).lineLimit(1).truncationMode(.middle)
                }
                table.disabled(model.busy)
                HStack {
                    Text("\(model.entries.count) 个项目").monospacedDigit()
                    Spacer()
                    Text("单文件上限 · 实时连接 32 GiB · 云盘 32 MiB")
                }.font(.caption).foregroundStyle(.secondary)
            }
            .frame(height: 350).padding([.horizontal, .bottom], AppTokens.compactMargin)
        } footer: {
            if model.share.writable {
                Button("重命名…", systemImage: "pencil") { editName(model.selected) }
                    .disabled(!model.canWrite || model.selected == nil)
                Button("删除…", systemImage: "trash", role: .destructive) { removing = model.selected }
                    .disabled(!model.canWrite || model.selected == nil)
            }
            Spacer()
            Button("关闭", role: .cancel) { model.close(); dismiss() }.keyboardShortcut(.cancelAction)
            Button(model.selected?.directory == true ? "打开文件夹" : "下载到本机…") {
                if let entry = model.selected { activate(entry) }
            }.buttonStyle(.borderedProminent).disabled(model.busy || model.selected == nil)
        }
        .alert(renaming == nil ? "新建文件夹" : "重命名", isPresented: $editing) {
            TextField("名称", text: $proposedName)
            Button("取消", role: .cancel) {}
            Button(renaming == nil ? "创建" : "重命名") {
                if let renaming { model.rename(renaming, to: proposedName) }
                else { model.createFolder(proposedName) }
            }.disabled(!MacSharedDirectory.validName(proposedName) || proposedName == renaming?.name)
        } message: {
            Text("\(peerName) · \(location)\n名称不能以点开头，不能包含斜线、反斜线或冒号。")
        }
        .confirmationDialog("从对方 Mac 永久删除？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing) { entry in
                Button("永久删除", role: .destructive) { model.delete(entry) }
                Button("取消", role: .cancel) {}
            } message: { entry in
                Text("\(peerName) · \(location) / \(entry.name)\n删除后无法撤销。只能删除文件或空文件夹。")
            }
        .onAppear { model.refresh() }
        .onDisappear { model.close() }
    }

    private var toolbar: some View {
        HStack(spacing: AppTokens.inlineGap) {
            Button("返回上一级", systemImage: "chevron.left", action: model.up)
                .labelStyle(.iconOnly).disabled(model.path.isEmpty).help("返回上一级")
            Text(location).lineLimit(1).truncationMode(.middle).help(location)
            AppStatusBadge(model.share.writable ? "读写" : "只读", severity: .info,
                           symbol: model.share.writable ? "pencil" : "eye").fixedSize()
            Spacer(minLength: 0)
            Button("刷新", systemImage: "arrow.clockwise", action: model.refresh)
                .labelStyle(.iconOnly).help("刷新目录（⌘R）").keyboardShortcut("r")
            if model.share.writable {
                Button("新建文件夹…", systemImage: "folder.badge.plus") { editName(nil) }.disabled(!model.canWrite)
                Button("上传…", systemImage: "arrow.up.doc", action: chooseUpload).disabled(!model.canWrite)
            }
        }.buttonStyle(.bordered)
    }

    private var table: some View {
        @Bindable var model = model
        return Table(model.entries, selection: $model.selection) {
            TableColumn("名称") { entry in
                HStack(spacing: AppTokens.inlineGap) {
                    Image(systemName: entry.directory ? "folder.fill" : "doc")
                        .foregroundStyle(entry.directory ? Color.accentColor : .secondary).frame(width: 18)
                    Text(entry.name).lineLimit(1).truncationMode(.middle).help(entry.name)
                }
            }.width(min: 160, ideal: 300)
            TableColumn("大小") { entry in
                Text(entry.directory ? "—" : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                    .foregroundStyle(.secondary)
            }.width(100)
            TableColumn("修改时间") { entry in AppTableDate(date: entry.modified).foregroundStyle(.secondary) }.width(152)
        }
        .appTable()
        .contextMenu(forSelectionType: String.self) { ids in
            if let entry = model.entries.first(where: { ids.contains($0.id) }) {
                Button(entry.directory ? "打开文件夹" : "下载到本机…") { activate(entry) }
                if model.canWrite {
                    Button("重命名…") { editName(entry) }
                    Button("删除…", role: .destructive) { removing = entry }
                }
            }
        } primaryAction: { ids in
            if let entry = model.entries.first(where: { ids.contains($0.id) }) { activate(entry) }
        }
        .overlay {
            if let progress = model.progress {
                VStack(spacing: AppTokens.inlineGap) {
                    ProgressView().controlSize(.small)
                    Text(progress)
                    Text("关闭会停止等待，已发出的操作仍可能完成。大文件可重新选择同一位置续传。")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding().appSurface()
            } else if model.entries.isEmpty && model.hasListing {
                Label("此文件夹没有可显示的项目", systemImage: "folder").foregroundStyle(.secondary)
            }
        }
    }

    private func editName(_ entry: MacFileEntry?) {
        renaming = entry
        proposedName = entry?.name ?? ""
        editing = true
    }

    private func activate(_ entry: MacFileEntry) {
        guard !model.busy else { return }
        if entry.directory { model.open(entry); return }
        let panel = NSSavePanel()
        panel.title = "下载到本机"
        panel.nameFieldStringValue = entry.name
        panel.message = "请选择新文件名。已有文件会保留，下载后不会自动打开。"
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.download(entry, to: url)
    }

    private func chooseUpload() {
        let panel = NSOpenPanel()
        panel.title = "上传到 \(peerName)"
        panel.message = "超过 32 MiB 的文件需实时连接，最大 32 GiB。重新选择同一文件可续传，已有文件不会被覆盖。"
        panel.prompt = "上传"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.upload(url)
    }
}
