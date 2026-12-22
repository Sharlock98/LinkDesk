import Foundation
import CryptoKit

// App-local storage. The private directory and its contents must stay with this macOS user.
// Anyone who can read both the local key and the encrypted records can recover the secrets.
struct LocalPasswords {
    private let folder: URL
    private let fm = FileManager.default

    init(root: URL = FileManager.default.urls(for:.applicationSupportDirectory,
                                              in:.userDomainMask)[0].appendingPathComponent("LinkDesk")) {
        folder = root.appendingPathComponent("Passwords", isDirectory:true)
    }

    private func location(_ pc: PC) -> URL {
        let digest = SHA256.hash(data:pc.loginIdentity)
        let name = digest.map { String(format:"%02x", $0) }.joined()
        return folder.appendingPathComponent(name + ".sealed")
    }

    func contains(_ pc: PC) -> Bool {
        pc.valid && fm.fileExists(atPath:location(pc).path)
    }

    private func key(create: Bool) throws -> SymmetricKey {
        let path = folder.appendingPathComponent("local.key")
        let permissions: [FileAttributeKey:Any] = [.posixPermissions:0o700]
        if create { try fm.createDirectory(at:folder, withIntermediateDirectories:true, attributes:permissions) }
        let attrs = try fm.attributesOfItem(atPath:folder.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              attrs[.ownerAccountID] as? UInt32 == getuid(),
              let mode = attrs[.posixPermissions] as? Int, mode & 0o077 == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        if create && !fm.fileExists(atPath:path.path) {
            let fresh = SymmetricKey(size:.bits256)
            try fresh.withUnsafeBytes { try Data($0).write(to:path,options:.withoutOverwriting) }
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:path.path)
        }
        let keyData = try Data(contentsOf:path)
        guard keyData.count == 32 else { throw CocoaError(.fileReadCorruptFile) }
        return SymmetricKey(data:keyData)
    }

    func read(_ pc: PC) throws -> String {
        let blob = try Data(contentsOf:location(pc))
        let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined:blob), using:key(create:false),
                                     authenticating:pc.loginIdentity)
        guard let text = String(data:bytes,encoding:.utf8), !text.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return text
    }

    func save(_ password: String, for pc: PC) throws {
        guard pc.valid, !password.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        let seal = try AES.GCM.seal(Data(password.utf8), using:key(create:true),
                                    authenticating:pc.loginIdentity)
        guard let data = seal.combined else { throw CocoaError(.fileWriteUnknown) }
        let path = location(pc)
        try data.write(to:path,options:.atomic)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:path.path)
    }

    func forget(_ pc: PC) throws {
        if contains(pc) { try fm.removeItem(at:location(pc)) }
    }
}

extension PC {
    var loginIdentity: Data {
        // Length-prefixed fields keep delimiters in account names unambiguous.
        var result = Data()
        for field in [host.lowercased(), port, user] {
            var length = UInt64(field.utf8.count).bigEndian
            withUnsafeBytes(of:&length) { result.append(contentsOf:$0) }
            result.append(contentsOf:field.utf8)
        }
        return result
    }
}
