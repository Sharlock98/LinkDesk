import Foundation
import Security

struct GameError: LocalizedError {
    let message: String
    init(_ message:String) { self.message = message }
    var errorDescription: String? { message }
}

// Kept separate from PC. RDP credentials, port and disconnect actions have no
// meaning on a Sunshine connection, even on a previously saved computer.
struct GameHost: Equatable {
    let address: String
    let port: Int

    init?(_ address:String, _ port:String) {
        let name = address.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        guard (1...253).contains(name.utf8.count),
              name.split(separator:".",omittingEmptySubsequences:false).allSatisfy({
                  (1...63).contains($0.count) && $0.first != "-" && $0.last != "-" &&
                  $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }), let number = Int(port), (1024...65514).contains(number) else { return nil }
        if name.allSatisfy({ $0.isNumber || $0 == "." }) {
            var addr = in_addr()
            guard inet_pton(AF_INET,name,&addr) == 1 else { return nil }
        }
        self.address = name
        self.port = number
    }

    var key: String { "\(address):\(port)" }
    var record: PC {
        var pc = PC()
        pc.host = address
        pc.port = String(port)
        pc.user = "Sunshine"
        return pc
    }
    var https: Int { port - 5 }
}

struct GameProfile: Codable, Equatable {
    enum Size: Int, CaseIterable, Codable {
        case hd = 720, full = 1080, quad = 1440, ultra = 2160
        var width: Int { rawValue * 16 / 9 }
        var title: String { "\(width) × \(rawValue)" }
    }
    enum Codec: String, CaseIterable, Codable {
        case auto = "自动", hevc = "HEVC", h264 = "H.264"
    }
    var size = Size.quad
    var fps = 60
    var mbps = 35
    var codec = Codec.auto
    var fullscreen = true
    var sound = true
    var stats = true
    var relativeMouse = true
    // Optional to read preferences from earlier builds without losing per-PC settings.
    private var smoothPlayback: Bool?
    var smoothing: Bool {
        get { smoothPlayback ?? true }
        set { smoothPlayback = newValue }
    }
    var appID: Int?
    static let rates = [30, 60, 90, 120]
    static let presets: [(String,Size,Int,Int)] = [
        ("流畅",.full,60,20), ("清晰",.quad,60,35), ("高帧率",.full,120,45)
    ]
    var valid: Bool { Self.rates.contains(fps) && (5...150).contains(mbps) }
    var preset: Int? { Self.presets.firstIndex { $0.1 == size && $0.2 == fps && $0.3 == mbps } }
    mutating func usePreset(_ index: Int) {
        guard Self.presets.indices.contains(index) else { return }
        (_,size,fps,mbps) = Self.presets[index]
    }
    static func load(_ host:GameHost, in defaults:UserDefaults) -> Self {
        guard let data = defaults.data(forKey:"Game.settings.\(host.key)"),
              let profile = try? JSONDecoder().decode(Self.self, from:data), profile.valid else { return Self() }
        return profile
    }
    func save(_ host:GameHost, in defaults:UserDefaults) {
        guard valid else { return }
        defaults.set(try? JSONEncoder().encode(self), forKey:"Game.settings.\(host.key)")
    }
}

struct GameIdentity: Codable {
    let id: String
    let certificate, privateKey: String
    var server: Data

    static func generate() throws -> Self {
        // RSA-2048 is the interoperable client identity for GameStream hosts.
        var config = CLIENT_KEYPAIR_CONFIG()
        let pair = "RSA".withCString { algorithm in
            "2048".withCString { bits -> PCLIENT_KEYPAIR? in
                config.algorithm = algorithm
                config.parameter = bits
                return LiGenerateClientKeyPair(&config)
            }
        }
        guard let pair else { throw GameError("无法生成配对证书。") }
        defer { LiFreeClientKeyPair(pair) }
        return Self(id:String(UUID().uuidString.replacingOccurrences(of:"-",with:"").prefix(16)),
                    certificate:String(cString:pair.pointee.clientCertPem),
                    privateKey:String(cString:pair.pointee.clientKeyPem),server:Data())
    }

    static func der(_ pem:String) throws -> Data {
        let data = pem.split(whereSeparator:\.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded:data), SecCertificateCreateWithData(nil,der as CFData) != nil
        else { throw GameError("无效的 Sunshine 配对证书。") }
        return der
    }

    func clientIdentity() throws -> SecIdentity {
        var bytes = [UInt8](repeating:0,count:4096)
        let length = ld_game_private_key(privateKey,&bytes,bytes.count)
        let attributes = [kSecAttrKeyType:kSecAttrKeyTypeRSA,kSecAttrKeyClass:kSecAttrKeyClassPrivate] as CFDictionary
        guard length > 0, let key = SecKeyCreateWithData(Data(bytes.prefix(Int(length))) as CFData,attributes,nil),
              let cert = SecCertificateCreateWithData(nil,try Self.der(certificate) as CFData),
              let identity = SecIdentityCreate(nil,cert,key)
        else { throw GameError("无法读取本机配对证书，请重新配对。") }
        return identity
    }
}

struct GameVault {
    let storage: LocalPasswords
    init(root:URL = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
        .appendingPathComponent("LinkDesk/GameMode",isDirectory:true)) {
        storage = LocalPasswords(root:root)
    }
    func contains(_ host:GameHost) -> Bool { storage.contains(host.record) }
    func load(_ host:GameHost) throws -> GameIdentity {
        let text = try storage.read(host.record)
        return try JSONDecoder().decode(GameIdentity.self,from:Data(text.utf8))
    }
    func save(_ identity:GameIdentity, for host:GameHost) throws {
        guard !identity.server.isEmpty else { throw GameError("配对未完成。") }
        try storage.save(String(decoding:JSONEncoder().encode(identity),as:UTF8.self),for:host.record)
    }
    func forget(_ host:GameHost) throws { try storage.forget(host.record) }
}

struct GameApplication: Equatable, Identifiable {
    let id: Int
    let name: String
}

struct GameResponse {
    private let root: XMLElement

    init(_ data:Data) throws {
        guard data.count <= 2_097_152, let text = String(data:data,encoding:.utf8),
              !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY"),
              let xml = try? XMLDocument(xmlString:text,options:[.nodeLoadExternalEntitiesNever]),
              let root = xml.rootElement(), root.name == "root",
              let status = root.attribute(forName:"status_code")?.stringValue else {
            throw GameError("主机的响应无效，请检查 Sunshine 地址和端口。")
        }
        switch status {
        case "200": break
        case "401": throw GameError("主机未接受当前配对。请先在 Sunshine 中核对设备，再重新配对。")
        case "403": throw GameError("主机拒绝了串流。请核对配对权限和加密设置。")
        case "503": throw GameError("主机无法开始串流。请检查显示器、编码器和本机桌面，确认没有其他会话占用。")
        default: throw GameError("Sunshine 返回错误 \(status.prefix(8))。请查看主机日志。")
        }
        self.root = root
    }

    subscript(_ key:String) -> String {
        root.elements(forName:key).first?.stringValue?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
    }
    var applications: [GameApplication] {
        var seen = Set<Int>()
        return root.elements(forName:"App").compactMap { entry in
            guard let raw = entry.elements(forName:"ID").first?.stringValue, let id = Int(raw),
                  id > 0, id <= Int(UInt32.max), seen.insert(id).inserted,
                  let title = entry.elements(forName:"AppTitle").first?.stringValue, !title.isEmpty else { return nil }
            return GameApplication(id:id,name:String(title.prefix(128)))
        }
    }
}

struct GameServer {
    let version: String
    let gfe: String
    let codecs: Int32
    let current: Int?
    let name: String
    let paired: Bool
    var hevc: Bool { codecs & SCM_HEVC != 0 }

    init(_ response:GameResponse) throws {
        let parts = response["appversion"].split(separator:".",omittingEmptySubsequences:false)
        guard parts.count == 4, parts.allSatisfy({ Int32($0) != nil }),
              response["state"].hasPrefix("SUNSHINE_") else {
            throw GameError("未识别到 Sunshine 游戏主机，请检查地址和 HTTP 端口。")
        }
        version = response["appversion"]
        gfe = response["GfeVersion"]
        name = String(response["hostname"].prefix(100))
        codecs = Int32(response["ServerCodecModeSupport"]) ?? SCM_H264
        let running = Int(response["currentgame"]) ?? 0
        current = response["state"].hasSuffix("_BUSY") && running > 0 ? running : nil
        paired = response["PairStatus"] == "1"
    }

    func chooseCodec(_ choice:GameProfile.Codec, hardwareHEVC:Bool) throws -> Bool {
        if choice == .hevc && (!hardwareHEVC || !hevc) {
            throw GameError("当前主机或 Mac 无法使用 HEVC。可选择「自动」回退到 H.264。")
        }
        return choice != .h264 && hevc && hardwareHEVC
    }
}
