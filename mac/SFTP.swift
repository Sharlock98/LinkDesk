import Foundation

struct FileEntry: Identifiable {
    let name: String
    let folder: Bool
    let size: UInt64?
    var modified: Date?
    var permissions: UInt32?
    var kind: String {
        if folder { return "文件夹" }
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? "文件" : ext.lowercased()
    }
    var mode: String {
        guard let permissions else { return "" }
        var text = folder ? "d" : "-"
        for (i,c) in "rwxrwxrwx".enumerated() {
            let bit = UInt32(1 << (8-i))
            let set = (permissions & bit) != 0
            if i % 3 == 2 && permissions & (1 << (11-i/3)) != 0 {
                text.append(i == 8 ? (set ? "t" : "T") : (set ? "s" : "S"))
            } else { text.append(set ? c : "-") }
        }
        return text
    }
    // Linux permits canonically equivalent names in the same directory.
    var id: Data { Data(name.utf8) }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") &&
            !name.contains("\\") && !name.contains("\0")
    }
}

struct FileListing {
    let path: String
    let items: [FileEntry]
    var omitted = 0

    func child(_ name: String) -> String {
        (path.hasSuffix("/") ? path : path + "/") + name
    }
}

struct TransferError: LocalizedError {
    let errorDescription: String?
    let conflict: Bool
    init(_ message: String, conflict: Bool = false) {
        errorDescription = message
        self.conflict = conflict
    }
}

// Keep all blocking libssh calls off the main actor and serialize access to each session.
actor SFTPClient {
    private var ssh: ssh_session?
    private var channel: sftp_session?
    private var fingerprint: String?
    private var endpoint: (host:String,port:UInt16,user:String)?
    private var sessionSecret: String?
    private var roundTrip = 0.0

    func close() {
        if let channel { sftp_free(channel) }
        if let ssh { ssh_disconnect(ssh); ssh_free(ssh) }
        channel = nil
        ssh = nil
        fingerprint = nil
        endpoint = nil
        sessionSecret = nil
        roundTrip = 0
    }

    var connected: Bool {
        guard let ssh, channel != nil else { return false }
        return ssh_is_connected(ssh) != 0
    }

    func handshake(host: String, port: UInt16, user: String) throws -> String {
        close()
        guard !host.isEmpty, port > 0, !user.isEmpty,
              host.rangeOfCharacter(from:.whitespacesAndNewlines) == nil,
              !host.contains("@"), !host.contains("/"), !host.contains("\0"), !user.contains("\0"),
              let session = ssh_new() else { throw TransferError("请检查设备地址、端口和用户名。") }
        ssh = session
        var number = UInt32(port)
        var timeout = 15
        var readConfig = false
        guard ssh_options_set(session,SSH_OPTIONS_PROCESS_CONFIG,&readConfig) == SSH_OK,
              ssh_options_set(session,SSH_OPTIONS_HOST,host) == SSH_OK,
              ssh_options_set(session,SSH_OPTIONS_USER,user) == SSH_OK,
              ssh_options_set(session,SSH_OPTIONS_PORT,&number) == SSH_OK,
              ssh_options_set(session,SSH_OPTIONS_TIMEOUT,&timeout) == SSH_OK,
              ssh_connect(session) == SSH_OK else {
            throw TransferError("无法建立 SSH 连接。请确认地址、端口及对方的 SSH 服务。")
        }
        var key: ssh_key?
        var digest: UnsafeMutablePointer<UInt8>?
        var count = 0
        defer { ssh_key_free(key); ssh_clean_pubkey_hash(&digest) }
        guard ssh_get_server_publickey(session,&key) == SSH_OK,
              ssh_get_publickey_hash(key,SSH_PUBLICKEY_HASH_SHA256,&digest,&count) == SSH_OK,
              let bytes = digest, count == 32 else { throw TransferError("无法读取 SSH 主机指纹。") }
        let value = "SHA256:" + Data(bytes:bytes,count:count).base64EncodedString()
            .replacingOccurrences(of:"=",with:"")
        endpoint = (host,port,user)
        fingerprint = value
        return value
    }

    func login(trusted: String, password: String) throws {
        try Task.checkCancellation()
        guard let ssh, fingerprint == trusted, channel == nil else { throw TransferError("主机指纹不匹配。") }
        let result = password.isEmpty ? ssh_userauth_agent(ssh,nil) : ssh_userauth_password(ssh,nil,password)
        guard result == SSH_AUTH_SUCCESS.rawValue else {
            throw TransferError(password.isEmpty ? "SSH 代理认证失败。请检查已加载的密钥或输入密码。" :
                                "SSH 登录失败。请核对用户名、密码及服务器允许的登录方式。")
        }
        guard let sftp = sftp_new(ssh) else { throw TransferError("无法打开 SFTP，请确认设备已启用 SFTP 服务。") }
        channel = sftp
        let start = ProcessInfo.processInfo.systemUptime
        guard sftp_init(sftp) == SSH_OK else { throw TransferError("SFTP 初始化失败，请重新连接。") }
        roundTrip = ProcessInfo.processInfo.systemUptime - start
        sessionSecret = password
    }

    // A libssh session is never shared across threads. Extra sessions are
    // bound to the active endpoint and must verify its key before authenticating.
    func workers(_ count: Int) async throws -> [SFTPClient] {
        try Task.checkCancellation()
        guard count > 0, let endpoint, let fingerprint, let password = sessionSecret, connected else { return [] }
        let openWorker: @Sendable () async -> SFTPClient? = {
            let worker = SFTPClient()
            do {
                try Task.checkCancellation()
                _ = try await worker.handshake(host:endpoint.host,port:endpoint.port,user:endpoint.user)
                try await worker.login(trusted:fingerprint,password:password)
                return worker
            } catch {
                await worker.close()
                return nil
            }
        }
        // Probe first so a changed password or a single-session policy cannot
        // cause a burst of rejected logins. Keep the original session usable.
        guard let first = await openWorker() else {
            if !Task.isCancelled { sessionSecret = nil }
            return []
        }
        return await withTaskGroup(of:SFTPClient?.self) { group in
            for _ in 1..<count { group.addTask(operation:openWorker) }
            var ready = [first]
            for await worker in group {
                if let worker { ready.append(worker) }
            }
            return ready
        }
    }

    private func session() throws -> sftp_session {
        try Task.checkCancellation()
        guard let channel, connected else { throw TransferError("连接已断开，请重新连接。") }
        return channel
    }

    // Resolve relative to the authenticated account, including SFTP-only
    // servers. Don't follow a symlink or create a missing desktop on login.
    func initialDirectory() throws -> (listing:FileListing, isDesktop:Bool) {
        let home = try list(".")
        for name in ["Desktop","桌面"] where home.items.contains(where:{ $0.folder && $0.name == name }) {
            do {
                let desktop = try list(home.child(name))
                return (desktop,true)
            } catch let error as TransferError {
                try Task.checkCancellation()
                if !connected { throw error }
            }
        }
        return (home,false)
    }

    func list(_ path: String) throws -> FileListing {
        let sftp = try session()
        let start = ProcessInfo.processInfo.systemUptime
        guard !path.contains("\0"), let resolved = sftp_canonicalize_path(sftp,path) else {
            throw TransferError("无法定位远端目录，请检查路径。")
        }
        defer { ssh_string_free_char(resolved) }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        roundTrip = roundTrip == 0 ? elapsed : (roundTrip * 3 + elapsed) / 4
        guard let current = String(validatingUTF8:resolved), !current.isEmpty,
              let dir = sftp_opendir(sftp,resolved) else {
            throw TransferError("无法打开远端目录，请检查访问权限。")
        }
        defer { sftp_closedir(dir) }
        var items = [FileEntry]()
        var omitted = 0
        while let entry = sftp_readdir(sftp,dir) {
            defer { sftp_attributes_free(entry) }
            try Task.checkCancellation()
            let attr = entry.pointee
            guard let raw = attr.name, let name = String(validatingUTF8:raw) else { omitted += 1; continue }
            if name == "." || name == ".." { continue }
            guard FileEntry.validName(name) else { omitted += 1; continue }
            let folder = attr.type == SSH_FILEXFER_TYPE_DIRECTORY
            guard folder || attr.type == SSH_FILEXFER_TYPE_REGULAR else { omitted += 1; continue }
            let size = attr.flags & UInt32(SSH_FILEXFER_ATTR_SIZE) == 0 ? nil : attr.size
            let modified = attr.flags & UInt32(SSH_FILEXFER_ATTR_ACMODTIME) == 0 ? nil :
                Date(timeIntervalSince1970:Double(attr.mtime))
            let permissions = attr.flags & UInt32(SSH_FILEXFER_ATTR_PERMISSIONS) == 0 ? nil : attr.permissions
            items.append(FileEntry(name:name,folder:folder,size:folder ? nil : size,
                                   modified:modified,permissions:permissions))
        }
        guard sftp_dir_eof(dir) != 0 else { throw TransferError("目录读取中断，请刷新或重新连接。") }
        items.sort { a,b in
            if a.folder != b.folder { return a.folder }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        return FileListing(path:current,items:items,omitted:omitted)
    }

    func ensureRemoteDirectory(_ path: String) throws {
        let sftp = try session()
        if sftp_mkdir(sftp,path,0o700) == SSH_OK { return }
        guard let attr = sftp_lstat(sftp,path) else { throw TransferError("无法创建远端文件夹，请检查写入权限。") }
        defer { sftp_attributes_free(attr) }
        guard attr.pointee.type == SSH_FILEXFER_TYPE_DIRECTORY else {
            throw TransferError("远端有同名文件或链接。",conflict:true)
        }
    }

    typealias Progress = @Sendable (UInt64,UInt64?) -> Void

    // libssh advances its offset when a request is issued. Consume replies in
    // request order. Larger requests are capped by the negotiated SFTP limits.
    private struct Request {
        var aio: sftp_aio?
        let length: Int
    }
    private static let block = 128 * 1024
    private var depth: Int {
        // Use fewer outstanding requests on local links and allow a wider
        // window on longer paths. Bound cancellation latency and memory.
        if roundTrip > 0.010 { return 64 }
        if roundTrip > 0.002 { return 32 }
        return 24
    }

    private func writeBlocks(_ input: FileHandle, file: sftp_file, size: UInt64,
                             progress: Progress) throws {
        var pending = [Request]()
        var sent: UInt64 = 0
        var nextUpdate = 0.0
        // Consume outstanding responses even on cancellation so the session can be reused.
        defer {
            for var request in pending { _ = sftp_aio_wait_write(&request.aio) }
        }
        func acknowledge() throws {
            var request = pending.removeFirst()
            guard sftp_aio_wait_write(&request.aio) == request.length else {
                throw TransferError("上传中断，请检查网络或远端可用空间。")
            }
            sent += UInt64(request.length)
            let now = ProcessInfo.processInfo.systemUptime
            if now >= nextUpdate || sent == size {
                progress(sent,size)
                nextUpdate = now + 0.15
            }
            try Task.checkCancellation()
        }
        let chunk = Int(min(UInt64(Self.block * 4),size+1))
        while let data = try input.read(upToCount:chunk), !data.isEmpty {
            try data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    try Task.checkCancellation()
                    if pending.count == depth { try acknowledge() }
                    var aio: sftp_aio?
                    // The server may negotiate a smaller limit than our preferred block.
                    let length = sftp_aio_begin_write(file,buffer.baseAddress!.advanced(by:offset),
                                                      min(Self.block,buffer.count-offset),&aio)
                    guard length > 0, aio != nil else { throw TransferError("上传请求失败，请检查网络连接。") }
                    pending.append(Request(aio:aio,length:length))
                    offset += length
                }
            }
        }
        while !pending.isEmpty { try acknowledge() }
        guard sent == size else { throw TransferError("上传不完整，请检查源文件后重试。") }
    }

    private func readBlocks(_ file: sftp_file, output: FileHandle, size: UInt64?,
                            start: UInt64 = 0, checkEOF: Bool = true,
                            progress: Progress) throws {
        var pending = [Request]()
        let capacity = Int(min(size ?? UInt64(Self.block),UInt64(Self.block)))
        var buffer = Data(count:max(1,capacity))
        var received: UInt64 = 0
        var requested: UInt64 = 0
        var nextUpdate = 0.0
        let changed = TransferError("文件大小已变化，请刷新目录后重新下载。")
        let interrupted = TransferError("下载中断，请检查网络连接。")
        func wait() -> Int {
            var request = pending.removeFirst()
            return buffer.withUnsafeMutableBytes { sftp_aio_wait_read(&request.aio,$0.baseAddress,$0.count) }
        }
        func drain() {
            while !pending.isEmpty { _ = wait() }
        }
        defer { drain() }
        func save(_ count: Int) throws {
            guard count > 0 else { throw interrupted }
            try buffer.withUnsafeBytes { raw in
                var done = 0
                while done < count {
                    let n = pwrite(output.fileDescriptor,raw.baseAddress!.advanced(by:done),count-done,
                                   off_t(start + received) + off_t(done))
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw TransferError("本机写入失败，请检查剩余空间。") }
                    done += n
                }
            }
            received += UInt64(count)
            let now = ProcessInfo.processInfo.systemUptime
            if now >= nextUpdate || received == size {
                progress(received,size)
                nextUpdate = now + 0.15
            }
        }
        if let size {
            guard start <= UInt64(Int64.max), size <= UInt64(Int64.max) - start else {
                throw TransferError("文件超出本机可保存的大小。")
            }
            var checkingEnd = false
            while received < size {
                try Task.checkCancellation()
                while pending.count < depth && requested < size {
                    var aio: sftp_aio?
                    let length = sftp_aio_begin_read(file,Int(min(UInt64(Self.block),size-requested)),&aio)
                    guard length > 0, aio != nil else { throw interrupted }
                    pending.append(Request(aio:aio,length:length))
                    requested += UInt64(length)
                }
                // Queue the EOF check with the last request. For a batch of
                // tiny files this avoids an extra round trip per download.
                if checkEOF && !checkingEnd && requested == size && pending.count < depth {
                    var probe: sftp_aio?
                    guard sftp_aio_begin_read(file,1,&probe) == 1, probe != nil else { throw interrupted }
                    pending.append(Request(aio:probe,length:1))
                    checkingEnd = true
                }
                let expected = pending[0].length
                let count = wait()
                guard count != 0, count <= expected else { throw changed }
                try save(count)
                if count < expected {
                    // A short reply can leave a gap before the next queued offset.
                    // Discard speculative replies, then continue from the last saved byte.
                    drain()
                    guard sftp_seek64(file,start + received) == SSH_OK else { throw interrupted }
                    break
                }
            }
            if received == size, checkingEnd {
                let eof = wait()
                guard eof >= 0 else { throw interrupted }
                guard eof == 0 else { throw changed }
                return
            }
        }
        // Check for growth even after a full-sized last block. Unknown lengths
        // and servers returning short reads are handled sequentially until EOF.
        while checkEOF || received != size {
            try Task.checkCancellation()
            let length = size.map { Int(min(UInt64(buffer.count),$0-received + (checkEOF ? 1 : 0))) } ?? buffer.count
            let count = buffer.withUnsafeMutableBytes { sftp_read(file,$0.baseAddress,length) }
            if count == 0 { break }
            if let size, count > 0, UInt64(count) > size-received { throw changed }
            try save(count)
        }
        guard size == nil || received == size else { throw changed }
        if size == nil { progress(received,nil) }
    }

    func upload(_ url: URL, to directory: FileListing, progress: Progress) throws {
        let sftp = try session()
        let name = url.lastPathComponent
        guard url.isFileURL, FileEntry.validName(name)
        else { throw TransferError("请选择普通文件，文件名不能包含反斜杠。") }
        let fd = open(url.path,O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw TransferError("无法打开本机文件。") }
        let input = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw TransferError("仅支持普通文件。")
        }
        let size = UInt64(info.st_size)
        let path = directory.child(name)
        // Exclusive creation avoids overwriting even a file added since the last listing.
        guard let file = sftp_open(sftp,path,O_WRONLY | O_CREAT | O_EXCL,0o600) else {
            if let attr = sftp_lstat(sftp,path) {
                sftp_attributes_free(attr)
                throw TransferError("远端已有同名项目。",conflict:true)
            }
            throw TransferError("无法新建「\(name)」。请检查同名文件或远端写入权限。")
        }
        var closed = false
        var complete = false
        defer {
            if !closed { sftp_close(file) }
            if !complete { sftp_unlink(sftp,path) }
        }
        try writeBlocks(input,file:file,size:size,progress:progress)
        try Task.checkCancellation()
        closed = true
        guard sftp_close(file) == SSH_OK else { throw TransferError("远端保存文件失败，请检查可用空间。") }
        complete = true
    }

    func download(_ entry: FileEntry, from directory: FileListing, to url: URL, replace: Bool = false, progress: Progress) throws {
        let sftp = try session()
        guard FileEntry.validName(entry.name), !entry.folder,
              let file = sftp_open(sftp,directory.child(entry.name),O_RDONLY,0) else {
            throw TransferError("无法打开远端文件，请刷新目录并检查读取权限。")
        }
        defer { sftp_close(file) }
        let output = try IncomingFile(url)
        try readBlocks(file,output:output.handle,size:entry.size,progress:progress)
        try output.publish(replace:replace)
    }

    func downloadPart(_ item: BatchItem, output: IncomingFile, range: Range<UInt64>, progress: Progress) throws {
        let sftp = try session()
        guard let file = sftp_open(sftp,item.remotePath,O_RDONLY,0) else {
            throw TransferError("无法打开远端文件。")
        }
        defer { sftp_close(file) }
        guard let stat = sftp_fstat(file) else { throw TransferError("无法确认远端文件大小。") }
        defer { sftp_attributes_free(stat) }
        try verifySnapshot(stat,item:item)
        guard sftp_seek64(file,range.lowerBound) == SSH_OK else { throw TransferError("远端不支持分段读取。") }
        try readBlocks(file,output:output.handle,size:range.upperBound-range.lowerBound,
                       start:range.lowerBound,checkEOF:range.upperBound == item.entry.size,progress:progress)
    }

    func verifyDownload(_ item: BatchItem) throws {
        let sftp = try session()
        guard let stat = sftp_lstat(sftp,item.remotePath) else { throw TransferError("无法再次确认远端文件。") }
        defer { sftp_attributes_free(stat) }
        try verifySnapshot(stat,item:item)
    }

    private func verifySnapshot(_ stat: sftp_attributes, item: BatchItem) throws {
        let attr = stat.pointee
        guard attr.flags & UInt32(SSH_FILEXFER_ATTR_SIZE) != 0, attr.size == item.entry.size,
              item.entry.modified == nil || (attr.flags & UInt32(SSH_FILEXFER_ATTR_ACMODTIME) != 0 &&
                  Date(timeIntervalSince1970:Double(attr.mtime)) == item.entry.modified) else {
            throw TransferError("远端文件已变化，请刷新后重试。")
        }
    }
}

// All ranges use positional writes to one private file. Publish it only once
// every worker has closed its remote handle and the complete size matches.
final class IncomingFile: Sendable {
    private let url: URL
    private let temp: URL
    let handle: FileHandle

    init(_ url: URL) throws {
        self.url = url
        temp = url.deletingLastPathComponent().appendingPathComponent(".linkdesk-\(UUID()).part")
        let fd = open(temp.path,O_WRONLY | O_CREAT | O_EXCL,0o600)
        guard fd >= 0 else { throw TransferError("无法创建本机临时文件，请检查保存位置。") }
        handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    }

    deinit { try? FileManager.default.removeItem(at:temp) }

    func publish(replace: Bool = false) throws {
        try handle.close()
        try Task.checkCancellation()
        let result = renamex_np(temp.path,url.path,replace ? 0 : UInt32(RENAME_EXCL))
        if result != 0 {
            if errno == EEXIST { throw TransferError("本机已有同名文件，请在远端的「操作」中选择「另存为」。",conflict:true) }
            throw TransferError("无法保存文件，请检查本机写入权限。")
        }
    }
}
