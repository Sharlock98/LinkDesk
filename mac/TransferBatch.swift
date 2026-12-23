import Foundation
import Darwin

extension FileListing {
    static func local(_ path: String) async throws -> FileListing {
        let url = URL(fileURLWithPath:(path as NSString).expandingTildeInPath,isDirectory:true).standardizedFileURL
        if url.path == NSHomeDirectory() { return try homeListing(url) }
        let fm = FileManager.default
        let names = try fm.contentsOfDirectory(atPath:url.path)
        var items = [FileEntry]()
        var omitted = 0
        for name in names {
            guard FileEntry.validName(name) else { omitted += 1; continue }
            try Task.checkCancellation()
            let file = url.appendingPathComponent(name)
            guard let attr = try? fm.attributesOfItem(atPath:file.path),
                  let type = attr[.type] as? FileAttributeType, type == .typeDirectory || type == .typeRegular else { omitted += 1; continue }
            let folder = type == .typeDirectory
            items.append(FileEntry(name:name,folder:folder,size:folder ? nil : attr[.size] as? UInt64,
                                   modified:attr[.modificationDate] as? Date,permissions:attr[.posixPermissions] as? UInt32))
        }
        return FileListing(path:url.path,items:items,omitted:omitted)
    }

    // Opening the browser must not probe Desktop, Documents, Downloads or
    // any other child. Read names and metadata from the home directory itself.
    static func homeListing(_ url: URL) throws -> FileListing {
        let fd = open(url.path,O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        defer { close(fd) }
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_ERROR | ATTR_CMN_NAME |
            ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_ACCESSMASK)
        request.fileattr = UInt32(ATTR_FILE_DATALENGTH)
        var buffer = [UInt8](repeating:0,count:64*1024)
        var items = [FileEntry]()
        var omitted = 0
        while true {
            try Task.checkCancellation()
            let count = getattrlistbulk(fd,&request,&buffer,buffer.count,0)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
            }
            try buffer.withUnsafeBytes { bytes in
                var offset = 0
                for _ in 0..<count {
                    // Darwin packs only the returned fields, in attribute order
                    // on 4-byte boundaries. Directories have no file-size slot.
                    var cursor = offset
                    var end = bytes.count
                    func take<T:BitwiseCopyable>(_ type:T.Type) throws -> T {
                        guard MemoryLayout<T>.size <= end-cursor else { throw POSIXError(.EIO) }
                        defer { cursor += MemoryLayout<T>.size }
                        return bytes.loadUnaligned(fromByteOffset:cursor,as:type)
                    }
                    let length = Int(try take(UInt32.self))
                    guard length >= 4, length <= bytes.count-offset else { throw POSIXError(.EIO) }
                    offset += length
                    end = offset
                    let present = try take(attribute_set_t.self)
                    func has(_ bit:Int32) -> Bool { present.commonattr & UInt32(bit) != 0 }
                    let error = has(ATTR_CMN_ERROR) ? try take(UInt32.self) : 0
                    guard error == 0, has(ATTR_CMN_NAME), has(ATTR_CMN_OBJTYPE) else { omitted += 1; continue }
                    let refOffset = cursor
                    let ref = try take(attrreference_t.self)
                    let kind = try take(UInt32.self)
                    let modified = has(ATTR_CMN_MODTIME) ? try take(timespec.self) : nil
                    let access = has(ATTR_CMN_ACCESSMASK) ? try take(UInt32.self) : nil
                    let size = present.fileattr & request.fileattr != 0 ? try take(Int64.self) : nil
                    let first = refOffset + Int(ref.attr_dataoffset)
                    let last = first + Int(ref.attr_length) - 1
                    let folder = kind == VDIR.rawValue
                    guard folder || kind == VREG.rawValue, first >= cursor, last >= first, last < end,
                          bytes[last] == 0, let name = String(bytes:bytes[first..<last],encoding:.utf8),
                          FileEntry.validName(name) else { omitted += 1; continue }
                    items.append(FileEntry(name:name,folder:folder,
                        size:folder ? nil : size.flatMap { UInt64(exactly:$0) },
                        modified:modified.map { Date(timeIntervalSince1970:Double($0.tv_sec) + Double($0.tv_nsec)/1e9) },
                        permissions:access.map { $0 & 0o7777 }))
                }
            }
        }
        return FileListing(path:url.path,items:items,omitted:omitted)
    }
}

// Paths on the remote host stay as UTF-8 SFTP paths. Never interpret them as
// local URLs. Each destination component comes from a validated basename.
struct BatchItem {
    let entry: FileEntry
    let local: URL
    let remoteParent: String
    var depth = 0

    var parent: FileListing { FileListing(path:remoteParent,items:[]) }
    var remotePath: String { parent.child(entry.name) }
}

struct BatchResult {
    var names = [String]()
    var files = 0
    var folders = 0
    var skipped = 0
    var failures = [String]()
    var blockedDepth: Int?
    var processed = 0

    mutating func finish(_ item: BatchItem, error: Error?) {
        if let error {
            if (error as? TransferError)?.conflict == true { skipped += 1 }
            else { failures.append("\(item.entry.name) · \(error.localizedDescription)") }
            if item.entry.folder { blockedDepth = item.depth }
        } else {
            if item.entry.folder { folders += 1 } else { files += 1 }
            if item.depth == 0 { names.append(item.entry.name) }
        }
    }
}

struct TransferPlan {
    var items: [BatchItem] = []
    var bytes: UInt64? = 0
    var last = false
    var skipped = 0
    var errors: [String] = []

    mutating func append(_ item: BatchItem) {
        items.append(item)
        if !item.entry.folder, let previous = bytes {
            if let size = item.entry.size, size <= UInt64.max - previous { bytes = previous + size }
            else { bytes = nil }
        }
    }
}

// Keep at most one page ahead. The scanner may list the next directory
// while the current page is being copied on independent SSH sessions.
private actor BatchScanner {
    let uploading: Bool
    private var stack = [BatchItem]()
    private var visited = Set<Data>()
    private var bytes: UInt64? = 0
    private var initial = TransferPlan()

    init(upload urls: [URL], download entries: [FileEntry], local: String, remote: String) throws {
        uploading = !urls.isEmpty
        var result = TransferPlan()
        let fm = FileManager.default
        for url in urls.reversed() {
            try Task.checkCancellation()
            let name = url.lastPathComponent
            guard url.isFileURL, FileEntry.validName(name) else { result.skipped += 1; continue }
            do {
                let attr = try fm.attributesOfItem(atPath:url.path)
                let type = attr[.type] as? FileAttributeType
                guard type == .typeDirectory || type == .typeRegular else { result.skipped += 1; continue }
                let entry = FileEntry(name:name,folder:type == .typeDirectory,size:attr[.size] as? UInt64)
                stack.append(BatchItem(entry:entry,local:url,remoteParent:remote))
            } catch { result.errors.append("\(name) · \(error.localizedDescription)") }
        }
        for entry in entries.reversed() {
            guard FileEntry.validName(entry.name) else { result.skipped += 1; continue }
            let url = URL(fileURLWithPath:local,isDirectory:true).appendingPathComponent(entry.name)
            stack.append(BatchItem(entry:entry,local:url,remoteParent:remote))
        }
        initial = result
    }

    func next(_ client: SFTPClient) async throws -> TransferPlan {
        var result = initial
        initial = TransferPlan()
        result.bytes = bytes
        let fm = FileManager.default
        while result.items.count < 128, let item = stack.popLast() {
            try Task.checkCancellation()
            guard item.entry.folder else { result.append(item); continue }
            do {
                let listing: FileListing
                if uploading {
                    guard try fm.attributesOfItem(atPath:item.local.path)[.type] as? FileAttributeType == .typeDirectory
                    else { result.skipped += 1; continue }
                    listing = try await FileListing.local(item.local.path)
                } else {
                    listing = try await client.list(item.remotePath)
                    guard listing.path.utf8.elementsEqual(item.remotePath.utf8) else {
                        result.skipped += 1
                        continue
                    }
                }
                guard visited.insert(Data(listing.path.utf8)).inserted else { result.skipped += 1; continue }
                result.append(item)
                result.skipped += listing.omitted
                for child in listing.items.reversed() {
                    stack.append(BatchItem(entry:child,local:item.local.appendingPathComponent(child.name),
                                           remoteParent:item.remotePath,depth:item.depth+1))
                }
            } catch {
                try Task.checkCancellation()
                if await !client.connected { throw error }
                result.errors.append("\(item.entry.name) · \(error.localizedDescription)")
            }
        }
        result.last = stack.isEmpty
        bytes = result.bytes
        return result
    }
}

extension SFTPClient {
    private func copy(_ item: BatchItem, uploading: Bool, progress: Progress) throws {
        try Task.checkCancellation()
        if item.entry.folder {
            if uploading { try ensureRemoteDirectory(item.remotePath); return }
            // Merge only into real directories. Never descend through an existing symlink.
            if mkdir(item.local.path,0o700) == 0 { return }
            guard errno == EEXIST else { throw TransferError("无法创建本机文件夹。") }
            let attr = try FileManager.default.attributesOfItem(atPath:item.local.path)
            guard attr[.type] as? FileAttributeType == .typeDirectory else {
                throw TransferError("本机有同名文件或链接。",conflict:true)
            }
        } else if uploading {
            try upload(item.local,to:item.parent,progress:progress)
        } else {
            if FileManager.default.fileExists(atPath:item.local.path) {
                throw TransferError("本机已有同名文件。",conflict:true)
            }
            try download(item.entry,from:item.parent,to:item.local,progress:progress)
        }
    }

    typealias BatchUpdate = @MainActor @Sendable (Int,Int?,String) -> Void
    private static let stripeThreshold: UInt64 = 64 * 1024 * 1024

    func transfer(upload urls: [URL], download entries: [FileEntry], local: String, remote: String,
                  meter: TransferMeter, update: BatchUpdate) async throws -> BatchResult {
        let scanner = try BatchScanner(upload:urls,download:entries,local:local,remote:remote)
        let uploading = !urls.isEmpty
        var page = try await scanner.next(self)
        let files = page.items.filter { !$0.entry.folder }
        let stripe = !uploading && page.last && files.count == 1 && (files.first?.entry.size ?? 0) >= Self.stripeThreshold
        let extra: Int
        if stripe { extra = 3 }
        else if !page.last || files.count >= 96 { extra = 7 }
        else if files.count >= 32 { extra = 4 }
        else if files.count >= 8 { extra = 2 }
        else if files.count >= 2 && (page.bytes ?? 0) >= 8 * 1024 * 1024 { extra = min(files.count-1,3) }
        else { extra = 0 }
        return try await withWorkers(extra) { helpers in
            var active = [self] + helpers
            let progress = BatchProgress(meter)
            var result = BatchResult()
            while true {
                try Task.checkCancellation()
                if page.last { progress.setTotal(page.bytes) }
                async let following = scanner.next(self)
                result = try await execute(page,uploading:uploading,workers:active,stripe:stripe && active.count > 1,
                                           progress:progress,previous:result,update:update)
                if page.last { break }
                page = try await following
                active = [self]
                for helper in helpers where await helper.connected { active.append(helper) }
            }
            return result
        }
    }

    private func withWorkers<T>(_ count: Int, work: ([SFTPClient]) async throws -> T) async throws -> T {
        let helpers = try await workers(count)
        do {
            try Task.checkCancellation()
            let result = try await work(helpers)
            for worker in helpers { await worker.close() }
            return result
        } catch {
            for worker in helpers { await worker.close() }
            throw error
        }
    }

    func saveAs(_ entry: FileEntry, from directory: FileListing, to url: URL, meter: TransferMeter) async throws {
        guard !entry.folder, FileEntry.validName(entry.name) else { throw TransferError("请选择普通文件。") }
        try await withWorkers((entry.size ?? 0) >= Self.stripeThreshold ? 3 : 0) { helpers in
            if helpers.isEmpty {
                try download(entry,from:directory,to:url,replace:true) { bytes,total in meter.record(bytes,total:total) }
            } else {
                let item = BatchItem(entry:entry,local:url,remoteParent:directory.path)
                let progress = BatchProgress(meter)
                progress.setTotal(entry.size)
                try await stripedDownload(item,workers:[self]+helpers,progress:progress,replace:true)
            }
        }
    }

    private struct Completed {
        let worker: SFTPClient
        let index: Int
        let error: Error?
    }

    private func execute(_ plan: TransferPlan, uploading: Bool, workers: [SFTPClient], stripe: Bool,
                         progress: BatchProgress, previous: BatchResult, update: BatchUpdate) async throws -> BatchResult {
        var result = previous
        result.skipped += plan.skipped
        result.failures += plan.errors
        let count = plan.last ? result.processed + plan.items.count : nil
        var nextUpdate = 0.0
        var free = workers
        // Always create parents before dispatching their children. Independent
        // regular files can finish out of order. At most one job per session.
        try await withThrowingTaskGroup(of:Completed.self) { group in
            func receive(_ job: Completed) async throws {
                let item = plan.items[job.index]
                progress.finish(job.index,expected:item.entry.size)
                result.finish(item,error:job.error)
                if let error = job.error, await !job.worker.connected {
                    if job.worker === self { throw error }
                } else { free.append(job.worker) }
            }
            for (index,item) in plan.items.enumerated() {
                try Task.checkCancellation()
                if let depth = result.blockedDepth, item.depth > depth {
                    result.skipped += 1
                    progress.finish(index,expected:item.entry.size)
                    continue
                }
                result.blockedDepth = nil
                while free.isEmpty, let completed = try await group.next() { try await receive(completed) }
                let now = ProcessInfo.processInfo.systemUptime
                if now >= nextUpdate || index == plan.items.count-1 {
                    await update(result.processed+index+1,count,item.entry.name)
                    nextUpdate = now + 0.1
                }
                if item.entry.folder || stripe {
                    do {
                        if item.entry.folder { try copy(item,uploading:uploading) { _,_ in } }
                        else { try await stripedDownload(item,workers:workers,progress:progress) }
                        result.finish(item,error:nil)
                    } catch {
                        try Task.checkCancellation()
                        guard connected else { throw error }
                        result.finish(item,error:error)
                    }
                } else {
                    guard let worker = free.popLast() else { throw TransferError("连接已断开，请重新连接。") }
                    group.addTask {
                        do {
                            try await worker.copy(item,uploading:uploading) { bytes,_ in progress.report(index,bytes:bytes) }
                            return Completed(worker:worker,index:index,error:nil)
                        } catch {
                            try Task.checkCancellation()
                            return Completed(worker:worker,index:index,error:error)
                        }
                    }
                }
            }
            while let job = try await group.next() { try await receive(job) }
        }
        try Task.checkCancellation()
        result.processed += plan.items.count
        return result
    }

    private func stripedDownload(_ item: BatchItem, workers: [SFTPClient], progress: BatchProgress, replace: Bool = false) async throws {
        guard let size = item.entry.size, size <= UInt64(Int64.max) else { throw TransferError("文件过大。") }
        if !replace && FileManager.default.fileExists(atPath:item.local.path) { throw TransferError("已有同名文件。",conflict:true) }
        let output = try IncomingFile(item.local)
        let length = size / UInt64(workers.count)
        try await withThrowingTaskGroup(of:Void.self) { group in
            for (index,worker) in workers.enumerated() {
                let start = length * UInt64(index)
                let end = index == workers.count-1 ? size : start + length
                group.addTask {
                    let report: Progress = { bytes,_ in progress.report(index,bytes:bytes) }
                    do {
                        try await worker.downloadPart(item,output:output,range:start..<end,progress:report)
                    } catch {
                        try Task.checkCancellation()
                        guard worker !== self else { throw error }
                        // Continue a failed helper range from its last completed
                        // write. A fresh handle rechecks size and modification time.
                        let done = progress.position(index)
                        let offset = done < end-start ? done : 0
                        try await self.downloadPart(item,output:output,range:(start+offset)..<end) { bytes,total in
                            report(offset+bytes,total)
                        }
                    }
                }
            }
            while let _ = try await group.next() {}
        }
        try Task.checkCancellation()
        guard try output.handle.seekToEnd() == size else { throw TransferError("下载不完整。") }
        try verifyDownload(item)
        try output.publish(replace:replace)
    }
}
