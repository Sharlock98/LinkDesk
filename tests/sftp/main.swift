import Foundation
import CoreTransferable
import UniformTypeIdentifiers

@main
struct SFTPTest {
    @MainActor
    static func testSharedPassword(root: URL, port: String, fingerprint: String) async throws {
        let domain = "LinkDesk.SFTP.Tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName:domain)!
        defer { defaults.removePersistentDomain(forName:domain) }
        defaults.set(fingerprint,forKey:"SFTP.host.[127.0.0.1]." + port)
        let passwords = LocalPasswords(root:root)
        let connections = Connections(defaults:defaults,passwords:passwords)
        var target = PC()
        target.host = "127.0.0.1"
        target.user = "sample"
        connections.select(target)
        connections.save()
        try passwords.save("test-only",for:target)
        var other = PC()
        other.host = target.host
        other.user = target.user
        other.port = "3390"
        connections.select(other)
        connections.save()
        connections.password = "unrelated"
        let files = Transfers(target,connections:connections)
        precondition(files.sharePassword && files.password.isEmpty && files.port == "22")
        let downloads = root.appendingPathComponent("Downloads",isDirectory:true)
        try FileManager.default.createDirectory(at:downloads,withIntermediateDirectories:false)
        files.openLocalStart(downloads:downloads,home:root.path)
        await files.operation?.value
        precondition(files.local.path == downloads.standardizedFileURL.path && files.local.back.isEmpty)
        files.openLocalStart(downloads:nil,home:root.path)
        precondition(files.operation == nil && files.local.path == downloads.standardizedFileURL.path)
        files.port = port
        precondition(!files.sharePassword && files.canShare)
        files.sharePassword = true
        files.connect()
        await files.operation?.value
        precondition(files.directory != nil && files.error.isEmpty)
        precondition(files.remote.path == "/" && files.remote.back.isEmpty)
        precondition(connections.pc == other && connections.password == "unrelated")
        try await testPanes(files,root:root)
        try await testBatch(files,root:root)
        files.disconnect()

        connections.select(target)
        connections.forgetPassword()
        precondition((try? files.credentials()) == nil)
        connections.password = "test-only"
        let firstLogin = Transfers(target,connections:connections)
        firstLogin.openLocalStart(downloads:root.appendingPathComponent("missing"),home:root.path)
        await firstLogin.operation?.value
        precondition(firstLogin.local.path == root.standardizedFileURL.path && firstLogin.error.isEmpty)
        let desktop = root.appendingPathComponent("remote/Desktop",isDirectory:true)
        try FileManager.default.createDirectory(at:desktop,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:desktop) }
        firstLogin.port = port
        firstLogin.sharePassword = true
        firstLogin.connect()
        await firstLogin.operation?.value
        precondition(firstLogin.directory != nil && firstLogin.error.isEmpty)
        precondition(firstLogin.remote.path == "/Desktop" && firstLogin.remote.back.isEmpty)
        firstLogin.browse(.remote,".")
        await firstLogin.operation?.value
        precondition(firstLogin.remote.path == "/" && firstLogin.remote.back == ["/Desktop"])
        print("Downloads and Desktop defaults, home fallback and manual navigation passed")
        precondition(connections.hasPassword && connections.password.isEmpty)
        precondition((try? passwords.read(target)) == "test-only" && !passwords.contains(other))
        firstLogin.disconnect()

        let retry = Transfers(target,connections:connections)
        retry.port = port
        retry.sharePassword = true
        retry.password = "invalid-test-secret"
        retry.connect()
        await retry.operation?.value
        precondition(retry.directory == nil && !retry.error.isEmpty)
        precondition((try? passwords.read(target)) == "test-only")
        retry.password = "temporary"
        retry.user = "other"
        precondition(!retry.canShare && !retry.sharePassword && retry.password.isEmpty)
        retry.user = target.user
        retry.sharePassword = true
        retry.host = "localhost"
        precondition(!retry.canShare && !retry.sharePassword)
        connections.remove(target)
        precondition((try? firstLogin.credentials()) == nil)
        print("SFTP shared login, first save, failed-login protection, account and endpoint isolation passed")
    }

    @MainActor
    static func testPanes(_ model: Transfers, root: URL) async throws {
        var many = BrowserState()
        let rows = (0..<5000).map { FileEntry(name:"file-\($0).txt",folder:false,size:UInt64($0)) }
        many.show(FileListing(path:"/",items:rows))
        many.order(by:.size)
        many.order(by:.size)
        precondition(many.visible.first?.size == 4999)
        many.filter = "file-4999."
        precondition(many.visible.count == 1)
        let fm = FileManager.default
        let local = root.appendingPathComponent("本机")
        let folder = local.appendingPathComponent("下载")
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        let name = "双栏传输 🌏.txt"
        let data = Data("LinkDesk 双栏传输".utf8)
        try data.write(to:local.appendingPathComponent(name))
        try Data().write(to:local.appendingPathComponent(".hidden"))
        model.browse(.local,local.path)
        await model.operation?.value
        precondition(model.local.visible.count == 3)
        model.local.order(by:.size)
        precondition(model.local.visible.last?.name == name)
        model.local.order(by:.size)
        precondition(model.local.visible.last?.name == ".hidden")
        model.local.showHidden = false
        precondition(model.local.visible.count == 2 && model.local.visible[0].folder)
        model.local.filter = "TXT"
        precondition(model.local.visible.count == 1)
        let source = model.local.visible[0]
        precondition(source.size == UInt64(data.count) && source.modified != nil && source.mode.count == 10)
        let home = model.remote.path
        model.browse(.remote,model.directory!.child("子目录"))
        await model.operation?.value
        precondition(model.remote.back.last == home && model.local.path == local.path)
        model.browse(.remote,home,via:.back)
        await model.operation?.value
        model.browse(.remote,model.remote.forward.last!,via:.forward)
        await model.operation?.value
        let drag = FileDrag(window:model.dragID,local:true,path:Data(model.local.path.utf8),ids:[source.id])
        let type = UTType(exportedAs:"local.linkdesk.entry")
        let bytes = try await drag.exported(as:type)
        guard case .internalDrag(let drop) = try await BrowserDrop(importing:bytes,contentType:type) else { fatalError() }
        precondition(drop.sourceEntries(in:model.local,windowID:UUID(),destination:.remote) == nil)
        precondition(drop.sourceEntries(in:model.local,windowID:model.dragID,destination:.local) == nil)
        let dragged = drop.sourceEntries(in:model.local,windowID:model.dragID,destination:.remote)!
        model.transfer(dragged,from:.local)
        await model.operation?.value
        precondition(model.averageSpeed?.hasSuffix("/s") == true && model.meter == nil)
        let remote = model.remote.selected!
        precondition(remote.name == name && remote.modified != nil && remote.mode == "-rw-------")
        model.transfer(remote,from:.remote)
        precondition(!model.error.isEmpty && model.operation == nil)
        model.browse(.local,folder.path)
        await model.operation?.value
        precondition(drop.sourceEntries(in:model.local,windowID:model.dragID,destination:.remote) == nil)
        precondition(model.local.filter.isEmpty && model.remote.selected?.name == name)
        model.transfer(remote,from:.remote)
        await model.operation?.value
        precondition(model.averageSpeed?.hasSuffix("/s") == true && model.meter == nil)
        let copy = try Data(contentsOf:folder.appendingPathComponent(name))
        precondition(copy == data && model.local.selected?.name == name && model.error.isEmpty)
        print("Dual-pane metadata, filtering, history, bidirectional transfer, collision and refresh passed")
    }

    @MainActor
    static func testBatch(_ model: Transfers, root: URL) async throws {
        let fm = FileManager.default
        let local = root.appendingPathComponent("batch")
        let target = root.appendingPathComponent("received")
        let project = local.appendingPathComponent("项目 🌐")
        let text = local.appendingPathComponent("sample.txt")
        let empty = local.appendingPathComponent("empty.bin")
        let contents = Data(repeating:42,count:200001)
        try fm.createDirectory(at:project.appendingPathComponent("src/empty"),withIntermediateDirectories:true)
        try fm.createDirectory(at:target,withIntermediateDirectories:true)
        try contents.write(to:text)
        try Data().write(to:empty)
        try contents.write(to:project.appendingPathComponent("src/文件.txt"))
        try contents.write(to:project.appendingPathComponent(".hidden"))
        try fm.createSymbolicLink(at:project.appendingPathComponent("loop"),withDestinationURL:project)
        model.browse(.remote,".")
        await model.operation?.value
        model.browse(.local,local.path)
        await model.operation?.value
        let rows = model.local.visible
        precondition(rows.count == 3 && rows[0].folder)
        model.local.select(rows[0].id)
        model.local.select(rows[2].id,modifiers:.command)
        precondition(model.local.group(containing:rows[0]).count == 2 && model.local.group(containing:rows[1]).count == 1)
        model.local.select(rows[2].id,modifiers:.command)
        precondition(model.local.selected?.folder == true)
        model.local.select(rows[0].id)
        model.local.select(rows[2].id,modifiers:.shift)
        precondition(model.local.selection.count == 3)
        let drag = FileDrag(window:model.dragID,local:true,path:Data(model.local.path.utf8),ids:model.local.selection)
        let type = UTType(exportedAs:"local.linkdesk.entry")
        let bytes = try await drag.exported(as:type)
        guard case .internalDrag(let drop) = try await BrowserDrop(importing:bytes,contentType:type),
              let entries = drop.sourceEntries(in:model.local,windowID:model.dragID,destination:.remote)
        else { fatalError("Missing batch drop") }
        model.transfer(entries,from:.local)
        await model.operation?.value
        precondition(model.error.isEmpty && model.remote.selection.count == 3,model.error + model.status)
        precondition(model.status.contains("跳过 1 项"))
        let original = model.remote.selectedItems

        var urls = [URL]()
        try Data("changed".utf8).write(to:text)
        try contents.write(to:project.appendingPathComponent("src/extra"))
        for url in [project,text] {
            guard case .finder(let file) = try await BrowserDrop(importing:url.dataRepresentation,contentType:.fileURL)
            else { fatalError("Missing Finder URL") }
            urls.append(file)
        }
        model.upload(urls)
        await model.operation?.value
        precondition(model.error.isEmpty && model.status.contains("上传 1 个文件"),model.error + model.status)
        model.browse(.local,target.path)
        await model.operation?.value
        model.transfer(original,from:.remote)
        await model.operation?.value
        precondition(model.error.isEmpty && model.local.selection.count == 3,model.error + model.status)
        let output = target.appendingPathComponent(project.lastPathComponent)
        for url in [target.appendingPathComponent(text.lastPathComponent),output.appendingPathComponent("src/文件.txt"),
                    output.appendingPathComponent("src/extra"),output.appendingPathComponent(".hidden")] {
            let data = try Data(contentsOf:url)
            precondition(data == contents)
        }
        precondition(fm.fileExists(atPath:output.appendingPathComponent("src/empty").path))
        precondition(!fm.fileExists(atPath:output.appendingPathComponent("loop").path))
        try fm.removeItem(at:output.appendingPathComponent("src"))
        let outside = root.appendingPathComponent("outside")
        try fm.createDirectory(at:outside,withIntermediateDirectories:true)
        try fm.createSymbolicLink(at:output.appendingPathComponent("src"),withDestinationURL:outside)
        try fm.removeItem(at:target.appendingPathComponent(empty.lastPathComponent))
        model.transfer(original,from:.remote)
        await model.operation?.value
        let escaped = try fm.contentsOfDirectory(atPath:outside.path)
        precondition(escaped.isEmpty && model.status.contains("下载 1 个文件"),model.error + model.status)
        let zero = try Data(contentsOf:target.appendingPathComponent(empty.lastPathComponent))
        precondition(zero.isEmpty)
        model.local.filter = "sample"
        model.local.selectAll()
        precondition(model.local.selected?.name == "sample.txt")
        // Cancel when the second item is about to start. The first file
        // must remain visible after refresh and the session must stay usable.
        let first = local.appendingPathComponent("keep-first")
        let last = local.appendingPathComponent("cancel-second")
        try contents.write(to:first)
        try contents.write(to:last)
        var sample: TransferMeter.Reading?
        let watcher = model.$status.sink { status in
            if status.contains("2/2") && status.contains("cancel-second") {
                sample = model.meter?.reading()
                model.operation?.cancel()
            }
        }
        model.upload([first,last])
        await model.operation?.value
        watcher.cancel()
        precondition(model.status == "已取消" && model.meter == nil,model.status)
        precondition(sample?.fraction == 0.5 && sample?.bytes == UInt64(contents.count))
        precondition(model.remote.visible.contains { $0.name == "keep-first" })
        precondition(!model.remote.visible.contains { $0.name == "cancel-second" })
        model.upload([first,last])
        await model.operation?.value
        precondition(model.remote.selected?.name == "cancel-second" && model.status.contains("跳过 1 项"))
        print("Aggregate progress, cancellation, refresh and retry passed")
        print("Batch drag, Finder URLs, multi-select, recursive round trip, merge, conflict and symlink protection passed")
    }

    static func testParallel(_ client: SFTPClient, root: URL, home: FileListing) async throws {
        let fm = FileManager.default
        let source = root.appendingPathComponent("parallel")
        let target = root.appendingPathComponent("out-parallel")
        let nested = source.appendingPathComponent("nested")
        try fm.createDirectory(at:nested,withIntermediateDirectories:true)
        try fm.createDirectory(at:target,withIntermediateDirectories:true)
        for i in 0..<270 {
            try Data("unique-\(i)".utf8).write(to:nested.appendingPathComponent("file-\(i)"))
        }
        func send(_ meter: TransferMeter) async throws -> BatchResult {
            try await client.transfer(upload:[source],download:[],local:root.path,remote:home.path,meter:meter) { _,_,_ in }
        }
        let cancelled = Task {
            try await client.transfer(upload:[source],download:[],local:root.path,remote:home.path,meter:TransferMeter()) { index,count,_ in
                if index == 128 {
                    precondition(count == nil)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do { _ = try await cancelled.value; fatalError("Parallel cancellation ignored") } catch is CancellationError {}
        let meter = TransferMeter()
        let result = try await send(meter)
        precondition(result.files > 0 && result.skipped > 0 && result.files+result.skipped == 270 && result.failures.isEmpty)
        precondition(meter.reading().fraction == 1)
        let entry = try await client.list(home.path).items.first { $0.name == "parallel" }!
        func receive() async throws -> BatchResult {
            try await client.transfer(upload:[],download:[entry],local:target.path,remote:home.path,meter:TransferMeter()) { _,_,_ in }
        }
        let received = try await receive()
        precondition(received.files == 270 && received.folders == 2 && received.failures.isEmpty)
        let output = target.appendingPathComponent("parallel/nested")
        for i in 0..<270 {
            let copy = try Data(contentsOf:output.appendingPathComponent("file-\(i)"))
            precondition(copy == Data("unique-\(i)".utf8))
        }
        try fm.removeItem(at:output)
        try Data("keep".utf8).write(to:output)
        let blocked = try await receive()
        precondition(blocked.files == 0 && blocked.skipped == 271 && blocked.failures.isEmpty)
        let preserved = try Data(contentsOf:output)
        precondition(preserved == Data("keep".utf8))

        // Have the loopback fixture reject all new connections. The original
        // authenticated session must finish without skipping any files.
        let flag = root.appendingPathComponent("one-session")
        try Data().write(to:flag)
        let small = (0..<12).map { nested.appendingPathComponent("file-\($0)") }
        let fallback = try await client.transfer(upload:small,download:[],local:root.path,remote:home.path,
                                                 meter:TransferMeter()) { _,_,_ in }
        try fm.removeItem(at:flag)
        precondition(fallback.files == 12 && fallback.failures.isEmpty)
        print("Parallel cancellation, cross-page retry, content verification, blocked subtrees and single-session fallback passed")
    }

    static func testRanges(_ client: SFTPClient, root: URL, home: FileListing) async throws {
        let source = root.appendingPathComponent("retry-range")
        let output = root.appendingPathComponent("ranges")
        let fm = FileManager.default
        try fm.createDirectory(at:output,withIntermediateDirectories:true)
        var payload = Data()
        for i in 0..<1025 { payload.append(Data(repeating:UInt8(truncatingIfNeeded:i),count:65536)) }
        try payload.write(to:source)
        try await client.upload(source,to:home) { _,_ in }
        let item = try await client.list(home.path).items.first { $0.name == "retry-range" }!
        let meter = TransferMeter()
        let result = try await client.transfer(upload:[],download:[item],local:output.path,remote:home.path,
                                               meter:meter) { _,_,_ in }
        precondition(result.files == 1 && result.failures.isEmpty,result.failures.description)
        precondition(meter.reading().bytes == UInt64(payload.count))
        precondition(fm.fileExists(atPath:root.appendingPathComponent("range-failed").path))
        let copy = try Data(contentsOf:output.appendingPathComponent(item.name))
        precondition(payload == copy)
        try fm.createDirectory(at:output.appendingPathComponent("stale"),withIntermediateDirectories:true)
        let saveAs = output.appendingPathComponent("overwrite")
        try Data("keep".utf8).write(to:saveAs)
        try await client.saveAs(item,from:home,to:saveAs,meter:TransferMeter())
        let saved = try Data(contentsOf:saveAs)
        precondition(saved == payload)
        var stale = item
        stale.modified = Date(timeIntervalSince1970:0)
        let changed = try await client.transfer(upload:[],download:[stale],local:output.path+"/stale",remote:home.path,
                                                meter:TransferMeter()) { _,_,_ in }
        precondition(changed.failures.count == 1)
        let contents = try fm.contentsOfDirectory(atPath:output.path+"/stale")
        precondition(!contents.contains { $0.hasSuffix(".part") || $0 == item.name })
        print("Multi-range download, interrupted worker recovery, changed file rejection and cleanup passed")
    }

    static func testSpeed() {
        let meter = TransferMeter(start:0)
        precondition(meter.reading(at:0).fraction == nil)
        meter.record(1_000_000,total:8_000_000,at:0.5)
        precondition(meter.reading(at:0.5).rate == 2_000_000)
        meter.record(2_000_000,total:8_000_000,at:1)
        meter.record(2_500_000,total:8_000_000,at:2)
        meter.record(3_500_000,total:8_000_000,at:2.5)
        let sample = meter.reading(at:2.5)
        precondition(sample.fraction == 0.4375 && sample.rate == 1_000_000 && sample.average == 1_400_000)
        precondition(meter.reading(at:4.6).rate == 0)
        precondition(TransferMeter.speed(500_000) == "500.0 KB/s" && TransferMeter.speed(123_400_000) == "123.4 MB/s")
        print("Rolling speed, idle reset, percentage and average passed")
    }

    static func testHomeListing(root:URL) throws {
        let fm = FileManager.default
        let home = root.appendingPathComponent("test-home",isDirectory:true)
        try fm.createDirectory(at:home,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:home) }
        for name in ["Desktop","Documents","Downloads"] {
            let child = home.appendingPathComponent(name,isDirectory:true)
            try fm.createDirectory(at:child,withIntermediateDirectories:false)
            try Data().write(to:child.appendingPathComponent("private.txt"))
        }
        try fm.createSymbolicLink(atPath:home.appendingPathComponent("shortcut").path,withDestinationPath:"Desktop")
        let file = home.appendingPathComponent(".样例🌏")
        try Data("test".utf8).write(to:file)
        try fm.setAttributes([.posixPermissions:0o640],ofItemAtPath:file.path)
        // Enough records for multiple kernel batches, including a short final record.
        for index in 0..<950 { try Data().write(to:home.appendingPathComponent("entry-\(index)")) }
        for _ in 0..<2 {
            let list = try FileListing.homeListing(home)
            let folders = list.items.filter(\.folder)
            precondition(list.items.count == 954 && list.omitted == 1)
            precondition(Set(folders.map(\.name)) == ["Desktop","Documents","Downloads"])
            precondition(folders.allSatisfy { $0.size == nil && $0.modified != nil })
            let entry = list.items.first { $0.name == ".样例🌏" }
            precondition(entry?.size == 4 && entry?.permissions == 0o640 && entry?.modified != nil)
        }
        print("Home listing across batches, folder metadata, hidden names and link exclusion passed")
    }

    static func main() async throws {
        testSpeed()
        let client = SFTPClient()
        let args = CommandLine.arguments
        let local = URL(fileURLWithPath:args[3])
        try testHomeListing(root:local)
        try await testSharedPassword(root:local,port:args[1],fingerprint:args[2])
        let fingerprint = try await client.handshake(host:"127.0.0.1",port:UInt16(args[1])!,user:"sample")
        precondition(fingerprint == args[2])
        do {
            try await client.login(trusted:"wrong",password:"test-only")
            fatalError("Accepted mismatched host key")
        } catch is TransferError {}
        try await client.login(trusted:fingerprint,password:"test-only")
        let home = try await client.list(".")
        try await testRanges(client,root:local,home:home)
        try await testParallel(client,root:local,home:home)
        precondition(home.items.first?.folder == true)
        let dir = try await client.list(home.child("子目录"))
        precondition(dir.items.count == 1)
        let parent = try await client.list(dir.child(".."))
        precondition(parent.path == home.path)
        let source = local.appendingPathComponent("测试 🌐.bin")
        let output = local.appendingPathComponent("result")
        let payload = Data((0..<180003).map { UInt8(truncatingIfNeeded:$0) })
        try payload.write(to:source)
        try await client.upload(source,to:dir) { _,_ in }
        try Data().write(to:source)
        do {
            try await client.upload(source,to:dir) { _,_ in }
            fatalError("Overwrote an existing file")
        } catch is TransferError {}
        let updated = try await client.list(dir.path)
        let item = updated.items.first(where:{ $0.name == source.lastPathComponent })!
        precondition(item.size == UInt64(payload.count) && item.name == source.lastPathComponent)
        try Data("keep".utf8).write(to:output)
        do {
            let stale = FileEntry(name:item.name,folder:false,size:1)
            try await client.download(stale,from:dir,to:output) { _,_ in }
            fatalError("Accepted changed size")
        } catch is TransferError {}
        do {
            try await client.download(item,from:dir,to:output) { _,_ in }
            fatalError("Overwrote local file without Save As")
        } catch is TransferError {}
        let previous = try Data(contentsOf:output)
        precondition(previous == Data("keep".utf8))
        try await client.download(item,from:dir,to:output,replace:true) { _,_ in }
        let result = try Data(contentsOf:output)
        precondition(result == payload)
        let short = local.appendingPathComponent("short-read")
        try payload.write(to:short)
        try await client.upload(short,to:dir) { _,_ in }
        let limited = try await client.list(dir.path).items.first { $0.name == "short-read" }!
        try await client.download(limited,from:dir,to:output,replace:true) { _,_ in }
        let shortResult = try Data(contentsOf:output)
        precondition(shortResult == payload)
        let unknown = FileEntry(name:item.name,folder:false,size:nil)
        try await client.download(unknown,from:dir,to:output,replace:true) { _,_ in }
        let unknownResult = try Data(contentsOf:output)
        precondition(unknownResult == payload)
        let download = Task {
            try await client.download(item,from:dir,to:output,replace:true) { _,_ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { try await download.value; fatalError("Download cancellation ignored") } catch is CancellationError {}
        let preserved = try Data(contentsOf:output)
        precondition(preserved == payload)
        print("Short reads, unknown file size, cancelled download and session reuse passed")
        try await client.upload(source,to:home) { _,_ in }
        let empty = try await client.list(".").items.first { $0.name == source.lastPathComponent }!
        try await client.download(empty,from:home,to:output,replace:true) { _,_ in }
        let zero = try Data(contentsOf:output)
        precondition(zero.isEmpty)
        try payload.write(to:local.appendingPathComponent("cancel"))
        let task = Task {
            try await client.upload(local.appendingPathComponent("cancel"),to:home) { _,_ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { try await task.value; fatalError("Cancellation ignored") } catch is CancellationError {}
        let files = try await client.list(".").items
        precondition(!files.contains { $0.name == "cancel" })
        precondition(!FileEntry.validName("../unsafe") && !FileEntry.validName(".."))
        await client.close()
        let agentKey = try await client.handshake(host:"127.0.0.1",port:UInt16(args[1])!,user:"sample")
        precondition(agentKey == fingerprint)
        try await client.login(trusted:fingerprint,password:"")
        let agentFiles = try await client.list(".")
        precondition(agentFiles.items.count == files.count)
        await client.close()
        print("SFTP host verification, password and agent login, listing, upload, download, collisions, empty files and cancellation passed")
    }
}
