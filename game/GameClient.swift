import Foundation
import Security
import VideoToolbox

// Per-request ephemeral sessions keep the launch secrets and pairing exchanges
// out of URL caches, shared credential storage, redirects and application logs.
private final class GameTLS: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let server: Data?
    let client: SecIdentity?
    init(_ identity:GameIdentity?) throws {
        server = identity?.server
        client = try identity?.clientIdentity()
    }

    func urlSession(_ session:URLSession, task:URLSessionTask,
                    willPerformHTTPRedirection response:HTTPURLResponse, newRequest request:URLRequest,
                    completionHandler:@escaping (URLRequest?) -> Void) { completionHandler(nil) }

    func urlSession(_ session:URLSession, task:URLSessionTask, didReceive challenge:URLAuthenticationChallenge,
                    completionHandler:@escaping (URLSession.AuthChallengeDisposition,URLCredential?) -> Void) {
        urlSession(session,didReceive:challenge,completionHandler:completionHandler)
    }

    func urlSession(_ session:URLSession, didReceive challenge:URLAuthenticationChallenge,
                    completionHandler:@escaping (URLSession.AuthChallengeDisposition,URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let server, let trust = space.serverTrust,
           let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
           let cert = chain.first, (SecCertificateCopyData(cert) as Data) == server {
            completionHandler(.useCredential,URLCredential(trust:trust))
        } else if space.authenticationMethod == NSURLAuthenticationMethodClientCertificate,
                  let client, challenge.previousFailureCount == 0 {
            completionHandler(.useCredential,URLCredential(identity:client,certificates:nil,persistence:.none))
        } else {
            completionHandler(.cancelAuthenticationChallenge,nil)
        }
    }
}

struct GameHostUnavailable: LocalizedError {
    let host: GameHost
    var errorDescription: String? {
        "无法连接 \(host.address) 的 \(host.https) 端口。若刚解锁 Windows，请稍等再刷新，或检查 Sunshine 和局域网访问。"
    }
}

struct GameClient {
    let host: GameHost

    private func request(_ path:String, query:String, identity:GameIdentity? = nil,
                         timeout:Double = 6, post:Data? = nil, type:String? = nil) async throws -> Data {
        try Task.checkCancellation()
        let secure = identity != nil
        let port = secure ? host.https : host.port
        let scheme = secure ? "https" : "http"
        guard let url = URL(string:"\(scheme)://\(host.address):\(port)\(path)?\(query)"),
              url.host?.lowercased() == host.address, url.port == port, url.path == path else {
            throw GameError("无法识别游戏主机地址。")
        }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = timeout
        let tls = try GameTLS(identity)
        let session = URLSession(configuration:config,delegate:tls,delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:timeout)
        req.setValue("close",forHTTPHeaderField:"Connection")
        if let post {
            req.httpMethod = "POST"
            req.httpBody = post
            req.setValue(type ?? "application/octet-stream",forHTTPHeaderField:"Content-Type")
        }
        do {
            let (bytes,response) = try await session.bytes(for:req,delegate:tls)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw GameError("Sunshine 拒绝了请求，请检查配对和主机状态。")
            }
            let maxSize = 2_097_152
            guard http.expectedContentLength <= maxSize else { throw GameError("主机响应过大。") }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maxSize else { throw GameError("主机响应过大。") }
                data.append(byte)
            }
            return data
        } catch {
            try Task.checkCancellation()
            if let problem = error as? GameError { throw problem }
            let code = (error as NSError).code
            if secure && (code == NSURLErrorCancelled || (-1206 ... -1200).contains(code)) {
                throw GameError("无法核对 Sunshine 证书。请先确认主机身份，若已重装请移除旧配对后重试。")
            }
            if code == NSURLErrorTimedOut && path == "/pair" { throw GameError("配对已超时，请重新获取配对码。") }
            if secure && (path == "/serverinfo" || path == "/applist") &&
                [NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut].contains(code) {
                throw GameHostUnavailable(host:host)
            }
            throw GameError("无法连接 \(host.address) 的 \(port) 端口，请确认 Sunshine 正在运行并允许局域网访问。")
        }
    }

    private func query(_ identity:GameIdentity?) -> String {
        "uniqueid=\(identity?.id ?? "LinkDesk")&uuid=\(UUID().uuidString)"
    }

    func server(_ identity:GameIdentity? = nil) async throws -> GameServer {
        let data = try await request("/serverinfo",query:query(identity),identity:identity)
        let server = try GameServer(GameResponse(data))
        if identity != nil && !server.paired { throw GameError("这台 Mac 已被主机取消配对，请重新配对。") }
        return server
    }

    func apps(_ identity:GameIdentity) async throws -> [GameApplication] {
        let data = try await request("/applist",query:query(identity),identity:identity)
        let apps = try GameResponse(data).applications
        guard !apps.isEmpty else { throw GameError("Sunshine 没有提供可用应用，请在主机端添加 Desktop 或游戏。") }
        return apps
    }

    func pair(onPIN:@escaping @Sendable (String) -> Void) async throws -> GameIdentity {
        ld_game_silence_logs()
        let info = try await server()
        var identity = try GameIdentity.generate()
        guard let pin = LiGeneratePairingPin() else { throw GameError("无法生成配对码。") }
        defer { LiFreePairingPin(pin) }
        var config = PAIRING_CONFIG()
        config.pin = UnsafePointer(pin)
        let context = identity.certificate.withCString { cert in
            identity.privateKey.withCString { key in
                identity.id.withCString { id in
                    info.version.withCString { version in
                        "LinkDesk".withCString { name in
                            config.clientCertPem = cert
                            config.clientKeyPem = key
                            config.clientDeviceName = name
                            config.uniqueId = id
                            config.appVersion = version
                            return LiAllocatePairingContext(&config)
                        }
                    }
                }
            }
        }
        guard let context else { throw GameError("无法初始化配对。") }
        defer { LiFreePairingContext(context) }
        var reply = Data()
        var failure: Error?
        while true {
            var next: PHTTP_REQUEST_DATA?
            let status = reply.withUnsafeBytes { bytes in
                LiNextPairingStep(context,&next,bytes.isEmpty ? nil : bytes.baseAddress?.assumingMemoryBound(to:UInt8.self),bytes.count)
            }
            if status == LI_PS_OK && !identity.server.isEmpty { return identity }
            guard status == LI_PS_SEND_REQ, let next else {
                if let failure { throw failure }
                if status == LI_PS_INCORRECT_PIN { throw GameError("配对码不匹配，请重新配对。") }
                if status == LI_PS_ALREADY_IN_PROGRESS { throw GameError("Sunshine 正在处理另一个配对请求。") }
                throw GameError("配对未完成，请在 Sunshine 确认来自 LinkDesk 的请求（\(status)）。")
            }
            defer { LiFreeHttpRequestData(next) }
            let step = next.pointee
            let path = String(cString:step.path)
            let params = step.query.map { String(cString:$0) } ?? ""
            reply = Data()
            do {
                if step.useHttps {
                    guard let pem = step.unverifiedCertPem else { throw GameError("缺少主机证书。") }
                    identity.server = try GameIdentity.der(String(cString:pem))
                }
                if step.timeoutMs == 0 { onPIN(String(cString:pin)) }
                if path == "/unpair" {
                    // The core requests cleanup only for an unfinished pairing.
                    // This must still be sent when the calling task was cancelled.
                    _ = try? await Task.detached { try await self.request(path,query:params,timeout:2) }.value
                    throw failure ?? GameError("配对未完成，请检查输入的配对码。")
                }
                reply = try await request(path,query:params,identity:step.useHttps ? identity : nil,
                    timeout:step.timeoutMs == 0 ? 120 : Double(step.timeoutMs)/1000,
                    post:step.postBody.map { Data(bytes:$0,count:step.postBodyLength) },
                    type:step.contentType.map { String(cString:$0) })
            } catch {
                failure = failure ?? error
            }
        }
    }

    // A launch authorizes a session. Never issue /cancel here or on teardown:
    // that endpoint terminates the user's running application on the host.
    func launch(_ identity:GameIdentity, profile:GameProfile, app:Int, displayHz:Int) async throws -> GameLaunch {
        let info = try await server(identity)
        guard profile.valid, app > 0 else { throw GameError("请检查画面参数和游戏选择。") }
        if let running = info.current, running != app {
            throw GameError("主机正在运行另一个应用。请刷新并继续当前会话，或在主机上先结束它。")
        }
        var video = LDGameOptions()
        video.width = Int32(profile.size.width)
        video.height = Int32(profile.size.rawValue)
        video.fps = Int32(profile.fps)
        video.bitrateKbps = Int32(profile.mbps * 1000)
        video.displayHz = Int32(clamping:displayHz)
        video.hevc = try info.chooseCodec(profile.codec,hardwareHEVC:VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC))
        video.sound = profile.sound
        guard ld_game_random(&video) else { throw GameError("无法创建会话密钥。") }
        let key = withUnsafeBytes(of:video.key) { $0.map { String(format:"%02x",$0) }.joined() }
        let iv = withUnsafeBytes(of:video.iv) { $0.loadUnaligned(as:Int32.self).bigEndian }
        let mode = "\(video.width)x\(video.height)x\(video.fps)"
        let args = query(identity) + "&appid=\(app)&mode=\(mode)&additionalStates=1&sops=0&rikey=\(key)&rikeyid=\(iv)"
            + "&localAudioPlayMode=0&surroundAudioInfo=196610&remoteControllersBitmap=0&gcmap=0&gcpersist=0"
            + String(cString:LiGetLaunchUrlQueryParameters())
        let path = info.current == nil ? "/launch" : "/resume"
        let reply = try GameResponse(await request(path,query:args,identity:identity,timeout:35))
        let url = try streamingURL(reply["sessionUrl0"])
        return GameLaunch(host:host,server:info,settings:video,url:url)
    }

    func streamingURL(_ value:String) throws -> String {
        // The companion server advertises an address on the interface that
        // received the HTTPS request. The core connects to the paired host.
        guard value.hasPrefix("rtspenc://"), value.utf8.count < 1024,
              !value.contains(where: { $0.isWhitespace }),
              let url = URLComponents(string:value), url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty, url.port == host.port+21 else {
            throw GameError("主机未返回有效的加密串流地址。请检查 Sunshine 版本和端口设置。")
        }
        return value
    }
}

struct GameLaunch {
    let host: GameHost
    let server: GameServer
    let settings: LDGameOptions
    let url: String
}
