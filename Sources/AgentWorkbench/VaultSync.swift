import CommonCrypto
import CryptoKit
import Foundation

// MARK: - Wire Format (`awb-vault-v1`, byte-for-byte compatible with Windows & Android)

let vaultFormatVersion = "awb-vault-v1"
let vaultKdfName = "pbkdf2-hmac-sha256"
let vaultCipherName = "aes-256-gcm"
let vaultDefaultIterations = 600_000
private let vaultMinIterations = 1_000
private let vaultMaxIterations = 2_000_000
let vaultGistFilename = "agent-workbench-vault.json"
let vaultPairingPrefix = "awb-sync://v1/"
let vaultGitHubApiBase = "https://api.github.com"

struct VaultSyncError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

struct VaultEnvelope: Codable, Equatable, Sendable {
    var format: String
    var kdf: String
    var iterations: Int
    var salt: String
    var cipher: String
    var nonce: String
    var aad: String
    var ciphertext: String
    var updated_at: Int
    var device_name: String

    init(
        format: String,
        kdf: String,
        iterations: Int,
        salt: String,
        cipher: String,
        nonce: String,
        aad: String,
        ciphertext: String,
        updated_at: Int = 0,
        device_name: String = ""
    ) {
        self.format = format
        self.kdf = kdf
        self.iterations = iterations
        self.salt = salt
        self.cipher = cipher
        self.nonce = nonce
        self.aad = aad
        self.ciphertext = ciphertext
        self.updated_at = updated_at
        self.device_name = device_name
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(String.self, forKey: .format)
        kdf = try c.decode(String.self, forKey: .kdf)
        iterations = try c.decode(Int.self, forKey: .iterations)
        salt = try c.decode(String.self, forKey: .salt)
        cipher = try c.decode(String.self, forKey: .cipher)
        nonce = try c.decode(String.self, forKey: .nonce)
        aad = try c.decode(String.self, forKey: .aad)
        ciphertext = try c.decode(String.self, forKey: .ciphertext)
        updated_at = try c.decodeIfPresent(Int.self, forKey: .updated_at) ?? 0
        device_name = try c.decodeIfPresent(String.self, forKey: .device_name) ?? ""
    }
}

struct SyncedProfile: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var gateway: String
    var model_catalog_url: String
    var api_key: String
    var updated_at: Int

    init(
        id: String,
        name: String,
        gateway: String,
        model_catalog_url: String = "",
        api_key: String = "",
        updated_at: Int = 0
    ) {
        self.id = id
        self.name = name
        self.gateway = gateway
        self.model_catalog_url = model_catalog_url
        self.api_key = api_key
        self.updated_at = updated_at
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        gateway = try c.decode(String.self, forKey: .gateway)
        model_catalog_url = try c.decodeIfPresent(String.self, forKey: .model_catalog_url) ?? ""
        api_key = try c.decodeIfPresent(String.self, forKey: .api_key) ?? ""
        updated_at = try c.decodeIfPresent(Int.self, forKey: .updated_at) ?? 0
    }
}

struct SyncedRoute: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var protocolName: String
    var sticky: Bool
    var recover_mode: String
    var default_model: String
    var rules: [RouteRule]
    var updated_at: Int

    enum CodingKeys: String, CodingKey {
        case id, name, sticky, recover_mode, default_model, rules, updated_at
        case protocolName = "protocol"
    }

    init(
        id: String,
        name: String,
        protocolName: String,
        sticky: Bool = true,
        recover_mode: String = "cooldown",
        default_model: String = "",
        rules: [RouteRule] = [],
        updated_at: Int = 0
    ) {
        self.id = id
        self.name = name
        self.protocolName = protocolName
        self.sticky = sticky
        self.recover_mode = recover_mode
        self.default_model = default_model
        self.rules = rules
        self.updated_at = updated_at
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        protocolName = try c.decodeIfPresent(String.self, forKey: .protocolName) ?? "anthropic"
        sticky = try c.decodeIfPresent(Bool.self, forKey: .sticky) ?? true
        recover_mode = try c.decodeIfPresent(String.self, forKey: .recover_mode) ?? "cooldown"
        default_model = try c.decodeIfPresent(String.self, forKey: .default_model) ?? ""
        rules = try c.decodeIfPresent([RouteRule].self, forKey: .rules) ?? []
        updated_at = try c.decodeIfPresent(Int.self, forKey: .updated_at) ?? 0
    }
}

struct VaultPayload: Codable, Equatable, Sendable {
    var schema: Int
    var updated_at: Int
    var profiles: [SyncedProfile]
    var routes: [SyncedRoute]
    var deleted_profiles: [String: Int]
    var deleted_routes: [String: Int]

    init(
        schema: Int = 1,
        updated_at: Int = 0,
        profiles: [SyncedProfile] = [],
        routes: [SyncedRoute] = [],
        deleted_profiles: [String: Int] = [:],
        deleted_routes: [String: Int] = [:]
    ) {
        self.schema = schema
        self.updated_at = updated_at
        self.profiles = profiles
        self.routes = routes
        self.deleted_profiles = deleted_profiles
        self.deleted_routes = deleted_routes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decode(Int.self, forKey: .schema)
        updated_at = try c.decodeIfPresent(Int.self, forKey: .updated_at) ?? 0
        profiles = try c.decodeIfPresent([SyncedProfile].self, forKey: .profiles) ?? []
        routes = try c.decodeIfPresent([SyncedRoute].self, forKey: .routes) ?? []
        deleted_profiles = try c.decodeIfPresent([String: Int].self, forKey: .deleted_profiles) ?? [:]
        deleted_routes = try c.decodeIfPresent([String: Int].self, forKey: .deleted_routes) ?? [:]
    }
}

struct VaultPairingBundle: Codable, Equatable, Sendable {
    var v: Int
    var provider: String
    var github_token: String
    var gist_id: String
    var webdav_url: String
    var webdav_user: String
    var webdav_password: String
    var allow_insecure_lan: Bool
    var passphrase: String

    init(
        v: Int = 1,
        provider: String,
        github_token: String = "",
        gist_id: String = "",
        webdav_url: String = "",
        webdav_user: String = "",
        webdav_password: String = "",
        allow_insecure_lan: Bool = false,
        passphrase: String = ""
    ) {
        self.v = v
        self.provider = provider
        self.github_token = github_token
        self.gist_id = gist_id
        self.webdav_url = webdav_url
        self.webdav_user = webdav_user
        self.webdav_password = webdav_password
        self.allow_insecure_lan = allow_insecure_lan
        self.passphrase = passphrase
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        provider = try c.decode(String.self, forKey: .provider)
        github_token = try c.decodeIfPresent(String.self, forKey: .github_token) ?? ""
        gist_id = try c.decodeIfPresent(String.self, forKey: .gist_id) ?? ""
        webdav_url = try c.decodeIfPresent(String.self, forKey: .webdav_url) ?? ""
        webdav_user = try c.decodeIfPresent(String.self, forKey: .webdav_user) ?? ""
        webdav_password = try c.decodeIfPresent(String.self, forKey: .webdav_password) ?? ""
        allow_insecure_lan = try c.decodeIfPresent(Bool.self, forKey: .allow_insecure_lan) ?? false
        passphrase = try c.decodeIfPresent(String.self, forKey: .passphrase) ?? ""
    }
}

enum VaultSyncDirection: String, Sendable {
    case merge
    case push
    case pull
}

struct VaultSyncDiffSummary: Equatable, Sendable {
    var addedProfiles = 0
    var updatedProfiles = 0
    var removedProfiles = 0
    var addedRoutes = 0
    var updatedRoutes = 0
    var removedRoutes = 0
    var totalProfiles = 0
    var totalRoutes = 0

    func formattedZh(direction: VaultSyncDirection) -> String {
        let verb: String
        switch direction {
        case .merge: verb = "已完成双向合并同步"
        case .push: verb = "已加密推送到远端"
        case .pull: verb = "已从远端拉取覆盖"
        }
        return "\(verb)：共 \(totalProfiles) 个调用配置（+\(addedProfiles) / ~\(updatedProfiles) / -\(removedProfiles)），\(totalRoutes) 个路由方案（+\(addedRoutes) / ~\(updatedRoutes) / -\(removedRoutes)）"
    }
}

// MARK: - Native E2EE Crypto (CommonCrypto PBKDF2-HMAC-SHA256 + CryptoKit AES-256-GCM)

enum VaultCrypto {
    static func deriveKey(passphrase: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        guard !passphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VaultSyncError(message: "请填写同步口令")
        }
        guard iterations >= vaultMinIterations && iterations <= vaultMaxIterations else {
            throw VaultSyncError(message: "保险库加密迭代次数超出允许范围")
        }
        let passBytes = Array(passphrase.utf8)
        let saltBytes = Array(salt)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = derived.withUnsafeMutableBytes { outBuf in
            passBytes.withUnsafeBufferPointer { passPtr in
                saltBytes.withUnsafeBufferPointer { saltPtr in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passPtr.baseAddress?.withMemoryRebound(to: Int8.self, capacity: passBytes.count) { $0 },
                        passBytes.count,
                        saltPtr.baseAddress,
                        saltBytes.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        outBuf.bindMemory(to: UInt8.self).baseAddress,
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw VaultSyncError(message: "PBKDF2 密钥派生失败")
        }
        return SymmetricKey(data: Data(derived))
    }

    static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw VaultSyncError(message: "生成安全随机数失败")
        }
        return Data(bytes)
    }

    static func encryptBytes(
        _ plaintext: Data,
        passphrase: String,
        salt: Data,
        nonce: Data,
        iterations: Int = vaultDefaultIterations,
        updatedAt: Int = Int(Date().timeIntervalSince1970),
        deviceName: String = Host.current().localizedName ?? "macOS"
    ) throws -> VaultEnvelope {
        guard salt.count == 16, nonce.count == 12 else {
            throw VaultSyncError(message: "加密盐或 Nonce 长度无效")
        }
        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let gcmNonce = try AES.GCM.Nonce(data: nonce)
        let sealed = try AES.GCM.seal(
            plaintext,
            using: key,
            nonce: gcmNonce,
            authenticating: Data(vaultFormatVersion.utf8)
        )
        var combined = Data()
        combined.append(sealed.ciphertext)
        combined.append(sealed.tag)
        return VaultEnvelope(
            format: vaultFormatVersion,
            kdf: vaultKdfName,
            iterations: iterations,
            salt: salt.base64EncodedString(),
            cipher: vaultCipherName,
            nonce: nonce.base64EncodedString(),
            aad: vaultFormatVersion,
            ciphertext: combined.base64EncodedString(),
            updated_at: updatedAt,
            device_name: deviceName
        )
    }

    static func encryptPayload(_ payload: VaultPayload, passphrase: String) throws -> VaultEnvelope {
        let salt = try randomBytes(count: 16)
        let nonce = try randomBytes(count: 12)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(payload)
        let now = max(payload.updated_at, Int(Date().timeIntervalSince1970))
        return try encryptBytes(
            data,
            passphrase: passphrase,
            salt: salt,
            nonce: nonce,
            iterations: vaultDefaultIterations,
            updatedAt: now
        )
    }

    static func decryptBytes(_ envelope: VaultEnvelope, passphrase: String) throws -> Data {
        guard envelope.format == vaultFormatVersion else {
            throw VaultSyncError(message: "不支持的保险库格式：\(envelope.format)")
        }
        guard envelope.kdf == vaultKdfName,
              envelope.cipher == vaultCipherName,
              envelope.aad == vaultFormatVersion else {
            throw VaultSyncError(message: "保险库加密算法声明与预期不符，已拒绝解密")
        }
        guard let salt = Data(base64Encoded: envelope.salt.trimmingCharacters(in: .whitespacesAndNewlines)),
              let nonceData = Data(base64Encoded: envelope.nonce.trimmingCharacters(in: .whitespacesAndNewlines)),
              let combined = Data(base64Encoded: envelope.ciphertext.trimmingCharacters(in: .whitespacesAndNewlines)),
              salt.count == 16,
              nonceData.count == 12,
              combined.count >= 16 else {
            throw VaultSyncError(message: "保险库加密参数损坏或长度无效")
        }
        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: envelope.iterations)
        let gcmNonce = try AES.GCM.Nonce(data: nonceData)
        let ctLen = combined.count - 16
        let ct = combined.prefix(ctLen)
        let tag = combined.suffix(16)
        let box = try AES.GCM.SealedBox(nonce: gcmNonce, ciphertext: ct, tag: tag)
        do {
            return try AES.GCM.open(box, using: key, authenticating: Data(vaultFormatVersion.utf8))
        } catch {
            throw VaultSyncError(message: "同步口令不正确，或远端保险库数据已被修改")
        }
    }

    static func decryptPayload(_ envelope: VaultEnvelope, passphrase: String) throws -> VaultPayload {
        let plaintext = try decryptBytes(envelope, passphrase: passphrase)
        let payload: VaultPayload
        do {
            payload = try JSONDecoder().decode(VaultPayload.self, from: plaintext)
        } catch {
            throw VaultSyncError(message: "解密后的保险库 JSON 格式损坏")
        }
        guard payload.schema == 1 else {
            throw VaultSyncError(message: "暂不支持保险库数据结构版本 \(payload.schema)")
        }
        return payload
    }

    static func encodePairingCode(_ bundle: VaultPairingBundle) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(bundle)
        let b64url = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return vaultPairingPrefix + b64url
    }

    static func decodePairingCode(_ raw: String) throws -> VaultPairingBundle {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(vaultPairingPrefix) else {
            throw VaultSyncError(message: "同步码格式无效，应以 awb-sync://v1/ 开头")
        }
        var b64 = String(trimmed.dropFirst(vaultPairingPrefix.count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = b64.count % 4
        if remainder > 0 {
            b64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: b64) else {
            throw VaultSyncError(message: "同步码解码失败，请确认粘贴完整")
        }
        let bundle: VaultPairingBundle
        do {
            bundle = try JSONDecoder().decode(VaultPairingBundle.self, from: data)
        } catch {
            throw VaultSyncError(message: "同步码内容无效")
        }
        guard bundle.v == 1, ["github_gist", "webdav"].contains(bundle.provider) else {
            throw VaultSyncError(message: "不支持的同步码版本或存储后端")
        }
        return bundle
    }
}

// MARK: - Deterministic Merge Engine

enum VaultMerger {
    private static func dedupKey(_ p: SyncedProfile) -> String {
        let name = p.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let gw = p.gateway.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        return "\(name)\u{0}\(gw)"
    }

    private static func remapRoute(_ route: SyncedRoute, map: [String: String]) -> SyncedRoute {
        guard !map.isEmpty else { return route }
        var copy = route
        copy.rules = route.rules.map { rule in
            var r = rule
            r.nodes = rule.nodes.map { node in
                var n = node
                if let target = map[node.profile_id] {
                    n.profile_id = target
                }
                return n
            }
            return r
        }
        return copy
    }

    static func merge(
        local: VaultPayload,
        remote: VaultPayload,
        direction: VaultSyncDirection,
        now: Int = Int(Date().timeIntervalSince1970)
    ) -> (VaultPayload, VaultSyncDiffSummary) {
        let localProfileMap = Dictionary(uniqueKeysWithValues: local.profiles.map { ($0.id, $0) })
        let localRouteMap = Dictionary(uniqueKeysWithValues: local.routes.map { ($0.id, $0) })

        var merged: VaultPayload
        switch direction {
        case .push:
            merged = local
        case .pull:
            merged = remote
        case .merge:
            var delProfiles = local.deleted_profiles
            for (id, ts) in remote.deleted_profiles {
                delProfiles[id] = max(delProfiles[id] ?? 0, ts)
            }
            var delRoutes = local.deleted_routes
            for (id, ts) in remote.deleted_routes {
                delRoutes[id] = max(delRoutes[id] ?? 0, ts)
            }

            var byId: [String: SyncedProfile] = [:]
            for p in local.profiles {
                if (delProfiles[p.id] ?? 0) > p.updated_at { continue }
                byId[p.id] = p
            }

            var remap: [String: String] = [:]
            for rp in remote.profiles {
                if (delProfiles[rp.id] ?? 0) > rp.updated_at { continue }
                if let existing = byId[rp.id] {
                    if rp.updated_at > existing.updated_at || (existing.api_key.isEmpty && !rp.api_key.isEmpty) {
                        byId[rp.id] = rp
                    }
                    continue
                }
                let rkey = dedupKey(rp)
                if let matchId = byId.first(where: { dedupKey($0.value) == rkey })?.key,
                   let existing = byId[matchId] {
                    if rp.updated_at > existing.updated_at {
                        byId.removeValue(forKey: matchId)
                        remap[matchId] = rp.id
                        byId[rp.id] = rp
                    } else {
                        remap[rp.id] = matchId
                    }
                } else {
                    byId[rp.id] = rp
                }
            }

            let profiles = byId.values.sorted {
                let lhs = $0.name.lowercased()
                let rhs = $1.name.lowercased()
                return lhs == rhs ? $0.id < $1.id : lhs < rhs
            }

            var routesById: [String: SyncedRoute] = [:]
            for lr in local.routes {
                if (delRoutes[lr.id] ?? 0) > lr.updated_at { continue }
                routesById[lr.id] = remapRoute(lr, map: remap)
            }
            for rr in remote.routes {
                if (delRoutes[rr.id] ?? 0) > rr.updated_at { continue }
                let remapped = remapRoute(rr, map: remap)
                if let existing = routesById[rr.id], existing.updated_at >= rr.updated_at {
                    continue
                }
                routesById[rr.id] = remapped
            }
            let routes = routesById.values.sorted {
                let lhs = $0.name.lowercased()
                let rhs = $1.name.lowercased()
                return lhs == rhs ? $0.id < $1.id : lhs < rhs
            }

            merged = VaultPayload(
                schema: 1,
                updated_at: max(now, max(local.updated_at, remote.updated_at)),
                profiles: profiles,
                routes: routes,
                deleted_profiles: delProfiles,
                deleted_routes: delRoutes
            )
        }
        if merged.updated_at == 0 {
            merged.updated_at = now
        }

        var summary = VaultSyncDiffSummary(
            totalProfiles: merged.profiles.count,
            totalRoutes: merged.routes.count
        )
        let mergedProfileIds = Set(merged.profiles.map(\.id))
        for p in merged.profiles {
            if let old = localProfileMap[p.id] {
                if old.name != p.name || old.gateway != p.gateway
                    || old.model_catalog_url != p.model_catalog_url || old.api_key != p.api_key {
                    summary.updatedProfiles += 1
                }
            } else {
                summary.addedProfiles += 1
            }
        }
        for id in localProfileMap.keys where !mergedProfileIds.contains(id) {
            summary.removedProfiles += 1
        }

        let mergedRouteIds = Set(merged.routes.map(\.id))
        for r in merged.routes {
            if let old = localRouteMap[r.id] {
                if old != r { summary.updatedRoutes += 1 }
            } else {
                summary.addedRoutes += 1
            }
        }
        for id in localRouteMap.keys where !mergedRouteIds.contains(id) {
            summary.removedRoutes += 1
        }

        return (merged, summary)
    }
}

// MARK: - Local Metadata & Strict 0o600 Secret Storage

struct VaultSyncSettings: Codable, Sendable {
    var provider: String = "" // "" | "github_gist" | "webdav"
    var github_login: String = ""
    var gist_id: String = ""
    var webdav_url: String = ""
    var webdav_user: String = ""
    var allow_insecure_lan: Bool = false
    var last_synced_at: Int = 0
    var last_sync_summary: String = ""
    var profile_timestamps: [String: Int] = [:]
    var route_timestamps: [String: Int] = [:]
    var deleted_profiles: [String: Int] = [:]
    var deleted_routes: [String: Int] = [:]
}

struct VaultSyncStatusSnapshot: Equatable, Sendable {
    var connected: Bool = false
    var provider: String = ""
    var githubLogin: String = ""
    var gistId: String = ""
    var webdavUrl: String = ""
    var webdavUser: String = ""
    var allowInsecureLan: Bool = false
    var hasPassphrase: Bool = false
    var lastSyncedAt: Int = 0
    var lastSyncSummary: String = ""
}

final class VaultSyncStore: Sendable {
    let rootDir: URL
    private let keysDir: URL
    private let settingsFile: URL

    init(rootDir: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/agent-workbench")) {
        self.rootDir = rootDir
        self.keysDir = rootDir.appendingPathComponent("keys")
        self.settingsFile = rootDir.appendingPathComponent("sync.json")
    }

    private func secretURL(_ field: String) -> URL {
        keysDir.appendingPathComponent(".sync-\(field).secret")
    }

    private func isSymlink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }

    func loadSettings() -> VaultSyncSettings {
        guard !isSymlink(settingsFile),
              let data = try? Data(contentsOf: settingsFile),
              let decoded = try? JSONDecoder().decode(VaultSyncSettings.self, from: data) else {
            return VaultSyncSettings()
        }
        return decoded
    }

    func saveSettings(_ settings: VaultSyncSettings) throws {
        guard !isSymlink(rootDir), !isSymlink(settingsFile) else {
            throw VaultSyncError(message: "同步配置文件路径异常")
        }
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(settings)
        let tmp = rootDir.appendingPathComponent(".sync-\(UUID().uuidString).tmp")
        try data.write(to: tmp, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        _ = try FileManager.default.replaceItemAt(settingsFile, withItemAt: tmp)
    }

    func readSecret(_ field: String) -> String? {
        let url = secretURL(field)
        guard !isSymlink(keysDir), !isSymlink(url),
              let raw = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func writeSecret(_ field: String, value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            clearSecret(field)
            return
        }
        guard !isSymlink(rootDir), !isSymlink(keysDir) else {
            throw VaultSyncError(message: "密钥目录异常，已拒绝保存同步凭据")
        }
        try FileManager.default.createDirectory(at: keysDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: keysDir.path)
        let url = secretURL(field)
        guard !isSymlink(url) else {
            throw VaultSyncError(message: "同步凭据文件异常")
        }
        let tmp = keysDir.appendingPathComponent(".sync-secret-\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else {
            throw VaultSyncError(message: "无法创建受保护的同步凭据文件")
        }
        let payload = Data((trimmed + "\n").utf8)
        let written = payload.withUnsafeBytes { buf in
            write(fd, buf.baseAddress, buf.count)
        }
        fchmod(fd, 0o600)
        close(fd)
        guard written == payload.count else {
            try? FileManager.default.removeItem(at: tmp)
            throw VaultSyncError(message: "写入同步凭据失败")
        }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }

    func clearSecret(_ field: String) {
        let url = secretURL(field)
        if !isSymlink(url), FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func noteProfileChanged(_ id: String) {
        var s = loadSettings()
        s.profile_timestamps[id] = Int(Date().timeIntervalSince1970)
        s.deleted_profiles.removeValue(forKey: id)
        try? saveSettings(s)
    }

    func noteProfileDeleted(_ id: String) {
        var s = loadSettings()
        s.profile_timestamps.removeValue(forKey: id)
        s.deleted_profiles[id] = Int(Date().timeIntervalSince1970)
        try? saveSettings(s)
    }

    func noteRouteChanged(_ id: String) {
        var s = loadSettings()
        s.route_timestamps[id] = Int(Date().timeIntervalSince1970)
        s.deleted_routes.removeValue(forKey: id)
        try? saveSettings(s)
    }

    func noteRouteDeleted(_ id: String) {
        var s = loadSettings()
        s.route_timestamps.removeValue(forKey: id)
        s.deleted_routes[id] = Int(Date().timeIntervalSince1970)
        try? saveSettings(s)
    }

    func status() -> VaultSyncStatusSnapshot {
        let s = loadSettings()
        let connected: Bool
        switch s.provider {
        case "github_gist":
            connected = !s.github_login.isEmpty && readSecret("github_token") != nil
        case "webdav":
            connected = !s.webdav_url.isEmpty
        default:
            connected = false
        }
        return VaultSyncStatusSnapshot(
            connected: connected,
            provider: s.provider,
            githubLogin: s.github_login,
            gistId: s.gist_id,
            webdavUrl: s.webdav_url,
            webdavUser: s.webdav_user,
            allowInsecureLan: s.allow_insecure_lan,
            hasPassphrase: readSecret("passphrase") != nil,
            lastSyncedAt: s.last_synced_at,
            lastSyncSummary: s.last_sync_summary
        )
    }
}

// MARK: - HTTP Transports (GitHub Private Gist & WebDAV / HTTPS)

enum VaultTransport {
    static func validateWebDavURL(_ raw: String, allowInsecureLan: Bool) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty else {
            throw VaultSyncError(message: "WebDAV 同步地址必须是完整的 http(s):// URL")
        }
        if url.user != nil || url.password != nil {
            throw VaultSyncError(message: "请勿将账号密码写在 URL 中，请填写在下方凭据栏")
        }
        if scheme == "http" {
            let low = host.lowercased()
            let loopback = low == "localhost" || low == "127.0.0.1" || low == "::1"
            let lan = loopback || low.hasSuffix(".local") || low.hasSuffix(".lan")
                || low.hasPrefix("10.") || low.hasPrefix("192.168.")
                || (low.hasPrefix("172.") && (16...31).contains(Int(low.split(separator: ".").dropFirst().first ?? "") ?? -1))
            if !loopback && !(allowInsecureLan && lan) {
                throw VaultSyncError(message: "远程 WebDAV 地址必须使用 HTTPS；如为可信局域网请勾选允许局域网 HTTP")
            }
        }
        return url
    }

    static func readLocalGhToken() -> String? {
        for candidate in ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"] {
            guard FileManager.default.isExecutableFile(atPath: candidate) else { continue }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: candidate)
            proc.arguments = ["auth", "token"]
            let out = Pipe()
            proc.standardOutput = out
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let text, !text.isEmpty { return text }
                }
            } catch {
                continue
            }
        }
        return nil
    }

    private static func makeGitHubRequest(_ url: URL, method: String, token: String, body: Data? = nil) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("agent-workbench/1.2", forHTTPHeaderField: "User-Agent")
        if let body {
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        return req
    }

    static func verifyGitHubToken(apiBase: String = vaultGitHubApiBase, token: String) async throws -> String {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw VaultSyncError(message: "请粘贴有效的 GitHub Token（需包含 gist 权限）")
        }
        guard let url = URL(string: "\(apiBase.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/user") else {
            throw VaultSyncError(message: "GitHub API 地址无效")
        }
        let (data, response) = try await URLSession.shared.data(for: makeGitHubRequest(url, method: "GET", token: trimmed))
        guard let http = response as? HTTPURLResponse else {
            throw VaultSyncError(message: "连接 GitHub 失败")
        }
        if http.statusCode == 401 {
            throw VaultSyncError(message: "GitHub Token 无效或已过期，请重新生成")
        }
        guard (200...299).contains(http.statusCode) else {
            throw VaultSyncError(message: "验证 GitHub 身份失败：HTTP \(http.statusCode)")
        }
        if let scopes = http.value(forHTTPHeaderField: "X-OAuth-Scopes")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !scopes.isEmpty {
            let list = scopes.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if !list.contains("gist") {
                throw VaultSyncError(message: "该 GitHub Token 缺少 gist 权限，请勾选 gist 后重新生成")
            }
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let login = (json["login"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !login.isEmpty else {
            throw VaultSyncError(message: "无法读取 GitHub 用户名")
        }
        return login
    }

    static func githubPull(
        apiBase: String = vaultGitHubApiBase,
        token: String,
        gistId: String?
    ) async throws -> (String?, VaultEnvelope?) {
        let base = apiBase.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var targetId = gistId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if targetId?.isEmpty == true { targetId = nil }

        if targetId == nil {
            guard let listUrl = URL(string: "\(base)/gists?per_page=100") else {
                throw VaultSyncError(message: "GitHub Gist 地址无效")
            }
            let (data, response) = try await URLSession.shared.data(for: makeGitHubRequest(listUrl, method: "GET", token: token))
            guard let http = response as? HTTPURLResponse else { throw VaultSyncError(message: "读取 Gist 列表失败") }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw VaultSyncError(message: "GitHub Token 无权访问 Gist，请确认已勾选 gist 权限")
            }
            guard (200...299).contains(http.statusCode) else {
                throw VaultSyncError(message: "查询 GitHub Gist 失败：HTTP \(http.statusCode)")
            }
            if let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for row in rows {
                    if let files = row["files"] as? [String: Any], files[vaultGistFilename] != nil {
                        if (row["public"] as? Bool) == true {
                            throw VaultSyncError(message: "检测到同名公开 Gist，为防数据暴露已拒绝使用；请删除该公开 Gist 后重试")
                        }
                        if let id = row["id"] as? String {
                            targetId = id
                            break
                        }
                    }
                }
            }
        }

        guard let id = targetId, let getUrl = URL(string: "\(base)/gists/\(id)") else {
            return (nil, nil)
        }
        let (data, response) = try await URLSession.shared.data(for: makeGitHubRequest(getUrl, method: "GET", token: token))
        guard let http = response as? HTTPURLResponse else { throw VaultSyncError(message: "读取 Gist 失败") }
        if http.statusCode == 404 { return (nil, nil) }
        guard (200...299).contains(http.statusCode) else {
            throw VaultSyncError(message: "读取 GitHub Gist 失败：HTTP \(http.statusCode)")
        }
        guard let gist = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw VaultSyncError(message: "GitHub Gist 响应格式无效")
        }
        if (gist["public"] as? Bool) == true {
            throw VaultSyncError(message: "目标 Gist 为公开状态，已拒绝同步；请仅使用私有 Secret Gist")
        }
        guard let files = gist["files"] as? [String: Any],
              let fileObj = files[vaultGistFilename] as? [String: Any] else {
            return (id, nil)
        }
        let content: String
        if (fileObj["truncated"] as? Bool) == true,
           let rawUrlStr = fileObj["raw_url"] as? String,
           let rawUrl = URL(string: rawUrlStr) {
            let (rawData, rawResp) = try await URLSession.shared.data(for: makeGitHubRequest(rawUrl, method: "GET", token: token))
            guard let rawHttp = rawResp as? HTTPURLResponse, (200...299).contains(rawHttp.statusCode) else {
                throw VaultSyncError(message: "下载完整保险库失败")
            }
            content = String(data: rawData, encoding: .utf8) ?? ""
        } else {
            content = (fileObj["content"] as? String) ?? ""
        }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (id, nil)
        }
        let envelope = try JSONDecoder().decode(VaultEnvelope.self, from: Data(content.utf8))
        return (id, envelope)
    }

    static func githubPush(
        apiBase: String = vaultGitHubApiBase,
        token: String,
        gistId: String?,
        envelope: VaultEnvelope
    ) async throws -> String {
        let base = apiBase.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let content = String(data: try encoder.encode(envelope), encoding: .utf8) ?? "{}"

        let cleanId = gistId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isPatch = cleanId != nil && !(cleanId!.isEmpty)
        let endpoint = isPatch ? "\(base)/gists/\(cleanId!)" : "\(base)/gists"
        guard let url = URL(string: endpoint) else {
            throw VaultSyncError(message: "GitHub Gist 地址无效")
        }
        var bodyObj: [String: Any] = [
            "description": "Agent Workbench Encrypted Vault (E2EE)",
            "files": [vaultGistFilename: ["content": content]],
        ]
        if !isPatch {
            bodyObj["public"] = false
        }
        let body = try JSONSerialization.data(withJSONObject: bodyObj)
        let (data, response) = try await URLSession.shared.data(
            for: makeGitHubRequest(url, method: isPatch ? "PATCH" : "POST", token: token, body: body)
        )
        guard let http = response as? HTTPURLResponse else {
            throw VaultSyncError(message: "上传加密保险库到 GitHub 失败")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw VaultSyncError(message: "GitHub Token 无权写入 Gist，请确认已勾选 gist 权限")
        }
        guard (200...299).contains(http.statusCode) else {
            throw VaultSyncError(message: "写入 GitHub Gist 失败：HTTP \(http.statusCode)")
        }
        guard let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw VaultSyncError(message: "GitHub 返回的 Gist 响应无效")
        }
        if (saved["public"] as? Bool) == true {
            throw VaultSyncError(message: "安全校验失败：远端 Gist 必须为私有")
        }
        if let id = saved["id"] as? String, !id.isEmpty {
            return id
        }
        if let cleanId, !cleanId.isEmpty { return cleanId }
        throw VaultSyncError(message: "未收到远端 Gist ID")
    }

    private static func applyWebDavAuth(_ req: inout URLRequest, user: String, password: String) {
        let u = user.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = password.trimmingCharacters(in: .whitespacesAndNewlines)
        if !u.isEmpty {
            let token = Data("\(u):\(p)".utf8).base64EncodedString()
            req.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        } else if !p.isEmpty {
            req.setValue("Bearer \(p)", forHTTPHeaderField: "Authorization")
        }
    }

    static func webdavPull(url raw: String, user: String, password: String, allowInsecureLan: Bool) async throws -> VaultEnvelope? {
        let url = try validateWebDavURL(raw, allowInsecureLan: allowInsecureLan)
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = "GET"
        req.setValue("agent-workbench/1.2", forHTTPHeaderField: "User-Agent")
        applyWebDavAuth(&req, user: user, password: password)
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VaultSyncError(message: "连接 WebDAV 同步地址失败")
        }
        if http.statusCode == 404 { return nil }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw VaultSyncError(message: "WebDAV 认证失败，请检查用户名或密码/Token")
        }
        guard (200...299).contains(http.statusCode) else {
            throw VaultSyncError(message: "读取 WebDAV 保险库失败：HTTP \(http.statusCode)")
        }
        guard let text = String(data: data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return try JSONDecoder().decode(VaultEnvelope.self, from: data)
    }

    static func webdavPush(url raw: String, user: String, password: String, allowInsecureLan: Bool, envelope: VaultEnvelope) async throws {
        let url = try validateWebDavURL(raw, allowInsecureLan: allowInsecureLan)
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = "PUT"
        req.setValue("agent-workbench/1.2", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        applyWebDavAuth(&req, user: user, password: password)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        req.httpBody = try encoder.encode(envelope)
        let (_, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VaultSyncError(message: "上传保险库到 WebDAV 失败")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw VaultSyncError(message: "WebDAV 写入被拒绝，请检查权限与凭据")
        }
        guard (200...299).contains(http.statusCode) else {
            throw VaultSyncError(message: "写入 WebDAV 保险库失败：HTTP \(http.statusCode)")
        }
    }
}
