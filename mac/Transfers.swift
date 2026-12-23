import SwiftUI

func byteCount(_ size: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount:Int64(clamping:size),countStyle:.file)
}

private struct TransferProgress: View {
    let meter: TransferMeter

    var body: some View {
        TimelineView(.periodic(from:.now,by:0.25)) { _ in
            let sample = meter.reading()
            HStack(spacing:10) {
                if let fraction = sample.fraction {
                    ProgressView(value:fraction).frame(width:110)
                    Text(fraction,format:.percent.precision(.fractionLength(1)))
                        .frame(width:51,alignment:.trailing)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(TransferMeter.speed(sample.rate))
                    .fontWeight(.semibold).foregroundStyle(Color.primary)
                    .frame(minWidth:83,alignment:.trailing)
                Text(byteCount(sample.bytes) + (sample.total.map { " / " + byteCount($0) } ?? ""))
            }.monospacedDigit().fixedSize().accessibilityElement(children:.combine)
        }
    }
}

@MainActor
final class Transfers: ObservableObject {
    private let target: PC
    private let connections: Connections
    @Published var host: String { didSet { if !oldValue.utf8.elementsEqual(host.utf8) { endpointChanged() } } }
    @Published var port = "22" { didSet { if oldValue != port { endpointChanged() } } }
    @Published var user: String { didSet { if !oldValue.utf8.elementsEqual(user.utf8) { endpointChanged() } } }
    @Published var sharePassword: Bool {
        didSet { if oldValue != sharePassword { password = "" } }
    }
    @Published var password = ""
    @Published var local = BrowserState()
    @Published var remote = BrowserState()
    var directory: FileListing? { remote.directory }
    let dragID = UUID()
    var device: String { host == target.host && !target.alias.isEmpty ? target.alias : (host.isEmpty ? "远程设备" : host) }
    var profiles: [PC] { connections.records }
    func newWindow(_ pc: PC) { connections.openTransfers?(pc) }
    @Published var status = ""
    @Published var error = ""
    @Published private(set) var meter: TransferMeter?
    @Published private(set) var averageSpeed: String?
    @Published private(set) var operation: Task<Void,Never>?
    private let client = SFTPClient()
    var busy: Bool { operation != nil }
    var valid: Bool { !host.isEmpty && !user.isEmpty && (UInt16(port) ?? 0) > 0 }

    init(_ pc: PC, connections: Connections) {
        target = pc
        self.connections = connections
        host = pc.host
        user = pc.user
        sharePassword = connections.savedProfile(pc)
    }

    var canShare: Bool {
        host.utf8.elementsEqual(target.host.utf8) && user.utf8.elementsEqual(target.user.utf8)
            && connections.savedProfile(target)
    }

    private func endpointChanged() {
        password = ""
        sharePassword = false
        error = ""
    }

    func credentials() throws -> (secret:String, update:Bool) {
        guard sharePassword else { return (password,false) }
        guard canShare else { throw TransferError("电脑或账户已更改，请重新选择电脑。") }
        return try connections.sharedPassword(for:target,entered:password)
    }

    func disconnect() {
        operation?.cancel()
        password = ""
        remote = BrowserState()
        error = ""
        status = ""
        averageSpeed = nil
        Task { await client.close() }
    }

    private func run(_ message: String, work: @escaping () async throws -> String) {
        guard !busy else { return }
        status = message
        error = ""
        averageSpeed = nil
        operation = Task {
            defer { operation = nil; meter = nil }
            do {
                status = try await work()
            } catch {
                status = ""
                if error is CancellationError { status = "已取消" }
                else { self.error = error.localizedDescription }
                let connected = await client.connected
                if directory == nil || !connected {
                    remote = BrowserState()
                    await client.close()
                }
            }
        }
    }

    private func verify(_ fingerprint: String, port: UInt16) throws {
        let key = "SFTP.host.[\(host.lowercased())].\(port)"
        let previous = connections.defaults.string(forKey:key)
        guard previous != fingerprint else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = previous == nil ? "确认 SSH 主机身份" : "SSH 主机指纹已更改"
        alert.informativeText = "请向设备管理员核对 \(host)（端口 \(port)）的指纹。无法确认时请取消。\n\n当前指纹\n\(fingerprint)" +
            (previous.map { "\n\n上次指纹\n" + $0 } ?? "")
        alert.addButton(withTitle:"取消")
        alert.addButton(withTitle:"仅本次信任")
        alert.addButton(withTitle:"信任并记住")
        switch alert.runModal() {
        case .alertSecondButtonReturn: break
        case .alertThirdButtonReturn: connections.defaults.set(fingerprint,forKey:key)
        default: throw CancellationError()
        }
    }

    func connect() {
        guard valid, !busy, let number = UInt16(port) else { return }
        let login: (secret:String, update:Bool)
        do { login = try credentials() }
        catch {
            if !canShare { sharePassword = false }
            self.error = error.localizedDescription
            return
        }
        password = ""
        run("正在连接 \(host)…") { [self] in
            let fingerprint = try await client.handshake(host:host,port:number,user:user)
            try Task.checkCancellation()
            try verify(fingerprint,port:number)
            try await client.login(trusted:fingerprint,password:login.secret)
            try Task.checkCancellation()
            if login.update {
                do { try connections.saveSharedPassword(login.secret,for:target) }
                catch { self.error = "SFTP 已连接，但共享密码未能保存。请检查电脑记录和目录权限。" }
            }
            let initial = try await client.initialDirectory()
            try Task.checkCancellation()
            remote.show(initial.listing)
            return initial.isDesktop ? "" : "远端桌面不可用，已打开远端主目录。"
        }
    }

    func openLocalStart(downloads:URL? = FileManager.default.urls(for:.downloadsDirectory,in:.userDomainMask).first,
                        home:String = NSHomeDirectory()) {
        guard local.directory == nil else { return }
        run("正在打开本机下载目录…") { [self] in
            if let downloads {
                do {
                    try await read(.local,downloads.path)
                    return ""
                } catch is CancellationError { throw CancellationError() }
                catch { try Task.checkCancellation() }
            }
            try await read(.local,home)
            return "本机下载目录不可用，已打开主目录。"
        }
    }

    private func read(_ side: FileSide, _ path: String, via action: Navigation = .open) async throws {
        let listing = try await (side == .local ? FileListing.local(path) : client.list(path))
        try Task.checkCancellation()
        if side == .local { local.show(listing,via:action) }
        else { remote.show(listing,via:action) }
    }

    func browse(_ side: FileSide, _ target: String, via action: Navigation = .open) {
        guard !target.isEmpty, side == .local || directory != nil else { return }
        run(side == .local ? "正在读取本机目录…" : "正在读取远端目录…") { [self] in
            try await read(side,target,via:action)
            return ""
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "打开目录"
        if panel.runModal() == .OK, let url = panel.url { browse(.local,url.path) }
    }

    private func measure(_ send: (TransferMeter) async throws -> Void) async throws {
        let meter = TransferMeter()
        self.meter = meter
        try await send(meter)
        let final = meter.reading()
        if final.bytes > 0 { averageSpeed = TransferMeter.speed(final.average) }
        self.meter = nil
    }

    func transfer(_ item: FileEntry, from side: FileSide, saveAs: Bool = false) {
        guard saveAs else { transfer([item],from:side); return }
        guard !busy, side == .remote, let directory, !item.folder,
              directory.items.contains(where:{ $0.id == item.id && !$0.folder }) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.name
        panel.canCreateDirectories = true
        if let folder = local.directory { panel.directoryURL = URL(fileURLWithPath:folder.path) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run("正在下载 \(item.name)") { [self] in
            try await measure { meter in
                try await client.saveAs(item,from:directory,to:url,meter:meter)
            }
            if url.deletingLastPathComponent().path == local.path {
                try await refreshDestination(.local,names:[url.lastPathComponent])
            }
            return "已下载到 \(url.path)"
        }
    }

    func transfer(_ entries: [FileEntry], from side: FileSide) {
        guard !busy, !entries.isEmpty, let directory, let folder = local.directory else { return }
        let source = side == .local ? folder : directory
        let ids = Set(entries.map(\.id))
        let items = source.items.filter { ids.contains($0.id) && FileEntry.validName($0.name) }
        guard items.count == entries.count else { return }
        if side == .local {
            upload(items.map { URL(fileURLWithPath:folder.child($0.name),isDirectory:$0.folder) })
            return
        }
        if items.count == 1, let item = items.first, !item.folder,
           FileManager.default.fileExists(atPath:folder.child(item.name)) {
            status = ""
            averageSpeed = nil
            error = "本机已有同名文件，请在远端的「操作」中选择「另存为」。"
            return
        }
        batch(upload:[],download:items)
    }

    func chooseUpload() {
        let panel = NSOpenPanel()
        panel.prompt = "上传"
        panel.message = "上传到 \(host) · \(remote.path)"
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = true
        if panel.runModal() == .OK { upload(panel.urls) }
    }

    func upload(_ urls: [URL]) {
        guard !busy, directory != nil, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return }
        batch(upload:urls,download:[])
    }

    private func batch(upload urls: [URL], download entries: [FileEntry]) {
        let uploading = !urls.isEmpty
        let direction = uploading ? "上传" : "下载"
        let destination: FileSide = uploading ? .remote : .local
        let localPath = local.path, remotePath = remote.path
        run("正在扫描\(direction)项目…") { [self] in
            let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
            defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
            try Task.checkCancellation()
            let meter = TransferMeter()
            self.meter = meter
            let result: BatchResult
            do {
                result = try await client.transfer(upload:urls,download:entries,local:localPath,remote:remotePath,
                                                   meter:meter) { index,count,name in
                    let position = count.map { "\(index)/\($0)" } ?? "第 \(index) 项 · 扫描中"
                    self.status = "正在\(direction) \(position) · \(name)"
                }
            } catch {
                self.meter = nil
                if directory != nil, await client.connected {
                    // Refresh completed items even when the transfer task is cancelled.
                    await Task { try? await self.refreshDestination(destination,names:[]) }.value
                }
                throw error
            }
            let final = meter.reading()
            if final.bytes > 0 { averageSpeed = TransferMeter.speed(final.average) }
            self.meter = nil
            try await refreshDestination(destination,names:result.names)
            var summary = "已\(direction) \(result.files) 个文件、\(result.folders) 个文件夹"
            if result.skipped > 0 { summary += " · 跳过 \(result.skipped) 项" }
            if let first = result.failures.first {
                self.error = "\(summary) · \(result.failures.count) 项失败，\(first)"
            }
            return summary
        }
    }

    private func refreshDestination(_ side: FileSide, names: [String]) async throws {
        do { try await read(side,side == .local ? local.path : remote.path,via:.refresh) }
        catch is CancellationError { throw CancellationError() }
        catch { throw TransferError("目录刷新失败，请手动刷新或重新连接。") }
        if side == .local { local.selectReceived(names) }
        else { remote.selectReceived(names) }
    }

}

struct TransferView: View {
    @ObservedObject var model: Transfers
    @FocusState private var focus: String?

    private var login: some View {
        VStack(alignment:.leading,spacing:18) {
            Label("连接 SFTP 服务器",systemImage:"externaldrive.connected.to.line.below")
                .font(.title2.weight(.semibold))
            Text("目标设备需开启 SSH 和 SFTP。可直接连接，无需先打开远程桌面。")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Grid(alignment:.leading,horizontalSpacing:12,verticalSpacing:14) {
                GridRow {
                    Text("设备地址")
                    HStack {
                        TextField("IP 地址或主机名",text:$model.host).focused($focus,equals:"host")
                        Text("端口")
                        TextField("22",text:$model.port).frame(width:68)
                    }
                }
                GridRow {
                    Text("用户名")
                    TextField("SSH 用户名",text:$model.user).focused($focus,equals:"user")
                }
                GridRow {
                    Text("密码")
                    SecureField(model.sharePassword ? "留空使用这台电脑的远程桌面密码" : "留空使用 SSH 代理中的密钥",
                                text:$model.password).focused($focus,equals:"password")
                }
            }.textFieldStyle(.roundedBorder).controlSize(.large)
            HStack {
                if model.canShare {
                    Toggle("与远程桌面共用密码",isOn:$model.sharePassword)
                        .toggleStyle(.checkbox)
                        .help("勾选后，输入的新密码将在 SFTP 登录成功后同时用于远程桌面。取消勾选可使用独立密码或 SSH 密钥。")
                } else {
                    Text("本次密码不会保存").foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                Button("连接") { model.connect() }.buttonStyle(.borderedProminent)
                    .controlSize(.large).keyboardShortcut(.defaultAction).disabled(!model.valid)
            }
            if model.sharePassword && !model.password.isEmpty {
                Text("登录成功后将更新这台电脑的共享密码。").font(.callout).foregroundStyle(.secondary)
            }
        }.frame(maxWidth:430).disabled(model.busy)
        .onAppear { focus = model.host.isEmpty ? "host" : (model.user.isEmpty ? "user" : "password") }
    }

    private var toolbar: some View {
        HStack(spacing:14) {
            Label("SFTP",systemImage:"folder.fill").font(.system(size:15,weight:.semibold))
            Divider().overlay(.white.opacity(0.18)).frame(height:22)
            Label(model.device,systemImage:"desktopcomputer")
                .lineLimit(1).truncationMode(.middle)
                .padding(.horizontal,13).frame(height:30)
                .background(.white.opacity(0.12),in:RoundedRectangle(cornerRadius:9))
            Menu {
                Button("新建 SFTP 连接…") { model.newWindow(PC()) }
                Divider()
                ForEach(model.profiles) { pc in
                    Button("\(pc.title) · \(pc.user)") { model.newWindow(pc) }
                }
            } label: { Image(systemName:"plus").frame(width:26,height:30) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("在新窗口中连接其他设备")
            Spacer()
            if model.directory != nil {
                Image(systemName:"lock.fill").foregroundStyle(.mint)
                Text("\(model.user)@\(model.host) · \(model.port)").lineLimit(1).truncationMode(.middle)
                Button("断开连接") { model.disconnect() }
                    .buttonStyle(.plain).disabled(model.busy)
                    .padding(.horizontal,12).frame(height:28)
                    .background(.white.opacity(0.12),in:RoundedRectangle(cornerRadius:8))
            }
        }.padding(.leading,90).padding(.trailing,18).frame(height:51)
            .font(.system(size:13,weight:.medium)).foregroundStyle(.white)
            .background(Color(red:0.20,green:0.22,blue:0.32)).environment(\.colorScheme,.dark)
    }

    private var footer: some View {
        HStack(spacing:10) {
            if let meter = model.meter {
                TransferProgress(meter:meter)
            } else if model.busy {
                ProgressView().controlSize(.small)
            } else if let speed = model.averageSpeed {
                Text("平均 " + speed).fontWeight(.medium).monospacedDigit().fixedSize()
            }
            if !model.error.isEmpty {
                Text(model.error).foregroundStyle(.red).textSelection(.enabled)
            } else if !model.status.isEmpty {
                Text(model.status).lineLimit(1).truncationMode(.middle).help(model.status)
            } else if model.directory != nil {
                Label("⌘ 多选，⇧ 连选。将文件或文件夹拖到另一栏，或从访达拖到右栏上传。",systemImage:"arrow.left.arrow.right")
            } else {
                Label("连接后可在本机与远端之间传输文件。",systemImage:"info.circle")
            }
            Spacer()
            if let task = model.operation { Button("取消") { task.cancel() } }
        }.foregroundStyle(.secondary).font(.system(size:12)).lineLimit(2)
            .padding(.horizontal,18).frame(height:38)
    }

    var body: some View {
        VStack(spacing:0) {
            toolbar
            HStack(spacing:0) {
                FileBrowser(model:model,state:$model.local,side:.local)
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                Divider()
                Group {
                    if model.directory == nil { login.padding(.horizontal,24) }
                    else { FileBrowser(model:model,state:$model.remote,side:.remote) }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }.disabled(model.busy)
            Divider()
            footer
        }.frame(minWidth:880,minHeight:500).background(Color(nsColor:.windowBackgroundColor)).ignoresSafeArea()
        .onAppear { model.openLocalStart() }
    }
}
