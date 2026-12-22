import Foundation

@main
struct TransferBenchmark {
    static func main() async throws {
        let args = CommandLine.arguments
        let root = URL(fileURLWithPath:args[3])
        let client = SFTPClient()
        let key = try await client.handshake(host:"127.0.0.1",port:UInt16(args[1])!,user:"sample")
        precondition(key == args[2])
        try await client.login(trusted:key,password:"test-only")
        let count = 128 * 1024 * 1024 + 137
        let bytes = Data((0..<65536).map { UInt8(truncatingIfNeeded:$0) })
        var sample = Data()
        for _ in 0..<2048 { sample.append(bytes) }
        sample.append(bytes.prefix(137))
        let folder = root.appendingPathComponent("received")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        func transfer(_ urls: [URL], _ entries: [FileEntry], _ dir: FileListing, bytes: Int) async throws -> Double {
            let meter = TransferMeter()
            let start = ProcessInfo.processInfo.systemUptime
            let result = try await client.transfer(upload:urls,download:entries,local:folder.path,remote:dir.path,
                                                   meter:meter) { _,_,_ in }
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            precondition(result.files == urls.count+entries.count && result.failures.isEmpty, result.failures.description)
            precondition(meter.reading().bytes == UInt64(bytes) && meter.reading().fraction == 1)
            return Double(bytes)/1e6/elapsed
        }
        for round in 1...3 {
            let source = root.appendingPathComponent("sample-\(round)")
            try sample.write(to:source)
            let dir = try await client.list(".")
            let target = folder.appendingPathComponent(source.lastPathComponent)
            let up = try await transfer([source],[],dir,bytes:count)
            let entry = try await client.list(".").items.first { $0.name == source.lastPathComponent }!
            let down = try await transfer([],[entry],dir,bytes:count)
            let copy = try Data(contentsOf:target)
            precondition(copy.count == count && copy == sample)
            try FileManager.default.removeItem(at:target)
            print(String(format:"Round %d   upload %.2f MB/s   download %.2f MB/s   byte comparison passed",
                         round,up,down))
        }
        let part = Data(sample.prefix(32768))
        let items = (0..<128).map { root.appendingPathComponent("small-\($0)") }
        for file in items { try part.write(to:file) }
        let remote = try await client.list(".")
        let up = try await transfer(items,[],remote,bytes:items.count*part.count)
        let files = try await client.list(".").items.filter { $0.name.hasPrefix("small-") }
        let down = try await transfer([],files,remote,bytes:items.count*part.count)
        precondition(files.count == items.count)
        for file in files {
            let copy = try Data(contentsOf:folder.appendingPathComponent(file.name))
            precondition(copy == part)
        }
        print(String(format:"128 x 32 KiB upload %.2f MB/s download %.2f MB/s byte comparison passed",up,down))
        await client.close()
    }
}
