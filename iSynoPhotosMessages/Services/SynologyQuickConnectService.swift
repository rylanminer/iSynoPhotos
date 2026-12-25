//
//  SynologyQuickConnectService.swift
//  iSynoPhotosMessages
//

import Foundation

/// Resolves a Synology QuickConnect ID (e.g. `my-nas` or `my-nas.quickconnect.to`)
/// to a reachable HTTPS/HTTP base URL via Synology's `Serv.php` directory and relay API.
actor SynologyQuickConnectService {
    private static let globalEndpoint = "https://global.quickconnect.to/Serv.php"
    private let urlSession: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(urlSession: URLSession = SynologyQuickConnectService.makeSession()) {
        self.urlSession = urlSession
    }

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config)
    }

    /// Extracts a QuickConnect ID if the input is a bare ID or a `*.quickconnect.to` /
    /// `*.direct.quickconnect.to` alias (without an IP-prefixed direct hostname).
    nonisolated static func extractQuickConnectID(from rawInput: String) -> String? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Strip scheme/path/port if the user pasted a URL.
        let host: String
        if trimmed.contains("://") {
            guard let parsed = URLComponents(string: trimmed), let parsedHost = parsed.host else {
                return nil
            }
            host = parsedHost.lowercased()
        } else {
            let noPath = trimmed.split(separator: "/", maxSplits: 1).first.map(String.init) ?? trimmed
            host = noPath.split(separator: ":", maxSplits: 1).first.map(String.init)?.lowercased() ?? noPath.lowercased()
        }

        // Bare QuickConnect ID (no dots, e.g. "rylanminer").
        if !host.contains(".") {
            let valid = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_")
            return host.unicodeScalars.allSatisfy({ valid.contains($0) }) ? host : nil
        }

        // Standard QuickConnect domain: <id>.quickconnect.to or <id>.quickconnect.cn
        for suffix in [".quickconnect.to", ".quickconnect.cn"] {
            if host.hasSuffix(suffix) {
                let prefix = String(host.dropLast(suffix.count))
                // Direct hostname without dashed IP prefix: <id>.direct.quickconnect.to
                if prefix.hasSuffix(".direct") {
                    let candidate = String(prefix.dropLast(".direct".count))
                    if !candidate.contains(".") && !candidate.isEmpty {
                        return candidate
                    }
                    // Already a full dashed-IP direct hostname like 1-2-3-4.id.direct.quickconnect.to.
                    return nil
                }
                if !prefix.contains(".") && !prefix.isEmpty {
                    return prefix
                }
            }
        }

        return nil
    }

    /// Resolves the given QuickConnect ID to the first reachable DSM base URL.
    func resolveServerURL(for quickConnectID: String) async throws -> URL {
        let serverID = quickConnectID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !serverID.isEmpty else {
            throw SynologyError.invalidServerURL
        }

        let (info, controlHost) = try await fetchServerInfo(serverID: serverID)

        // 1. Probe direct candidates (DDNS/FQDN, direct.quickconnect.to HTTPS, LAN HTTP).
        let candidates = buildDirectCandidates(serverID: serverID, info: info)
        for candidate in candidates {
            if await isDSMReachable(at: candidate) {
                return candidate
            }
        }

        // 2. Fall back to requesting a QuickConnect relay tunnel (valid *.quickconnect.to HTTPS cert).
        let relayURLs = try await requestRelayTunnel(serverID: serverID, controlHost: controlHost)
        for relayURL in relayURLs {
            if await isDSMReachable(at: relayURL) {
                return relayURL
            }
        }

        // Even if the pingpong probe timed out during tunnel spin-up, return the first relay URL.
        if let firstRelay = relayURLs.first {
            return firstRelay
        }

        throw SynologyError.quickConnectFailed(
            "Could not reach '\(serverID)' via direct connection or QuickConnect relay."
        )
    }

    // MARK: - Serv.php RPC Calls

    private func fetchServerInfo(serverID: String) async throws -> (QCResponseEntry, String) {
        var controlHost = "global.quickconnect.to"
        let payload = [
            QCCommand(
                version: 1,
                command: "get_server_info",
                stopWhenError: false,
                stopWhenSuccess: false,
                id: "dsm_portal_https",
                serverID: serverID,
                isGoFile: false
            )
        ]

        var response = try await postCommands(payload, endpoint: Self.globalEndpoint)

        // errno == 4 means we must retry against the regional control host returned in `sites`.
        if let first = response.first, first.errno == 4, let site = first.sites?.first, !site.isEmpty {
            controlHost = site
            response = try await postCommands(payload, endpoint: "https://\(site)/Serv.php")
        }

        guard let entry = response.first else {
            throw SynologyError.quickConnectFailed("Empty response from QuickConnect directory.")
        }

        if let errno = entry.errno, errno != 0 {
            throw SynologyError.quickConnectFailed("QuickConnect lookup failed (error \(errno)).")
        }

        if let envControlHost = entry.env?.controlHost, !envControlHost.isEmpty {
            controlHost = envControlHost
        }

        return (entry, controlHost)
    }

    private func requestRelayTunnel(serverID: String, controlHost: String) async throws -> [URL] {
        let payload = [
            QCCommand(
                version: 1,
                command: "request_tunnel",
                stopWhenError: false,
                stopWhenSuccess: true,
                id: "dsm_portal_https",
                serverID: serverID,
                isGoFile: false
            ),
            QCCommand(
                version: 1,
                command: "request_tunnel",
                stopWhenError: false,
                stopWhenSuccess: true,
                id: "dsm_portal",
                serverID: serverID,
                isGoFile: false
            )
        ]

        let endpoint = "https://\(controlHost)/Serv.php"
        let entries = try await postCommands(payload, endpoint: endpoint)

        var urls: [URL] = []
        for entry in entries {
            guard entry.errno == 0 || entry.errno == nil, let service = entry.service else {
                continue
            }

            let relayPort = service.relayPort.flatMap { $0 > 0 ? $0 : nil }
            let relayHosts = [service.relayDN, service.relayDualstack].compactMap { value -> String? in
                guard let value, !value.isEmpty else { return nil }
                return value
            }

            for host in relayHosts {
                if let port = relayPort, let url = makeURL(scheme: "https", host: host, port: port) {
                    appendUnique(url, to: &urls)
                }
                if let url = makeURL(scheme: "https", host: host, port: nil) {
                    appendUnique(url, to: &urls)
                }
            }
        }

        if urls.isEmpty {
            let errorCode = entries.compactMap(\.errno).first(where: { $0 != 0 })
            if let errorCode {
                throw SynologyError.quickConnectFailed("QuickConnect relay request failed (error \(errorCode)).")
            }
        }

        return urls
    }

    private func postCommands(_ commands: [QCCommand], endpoint: String) async throws -> [QCResponseEntry] {
        guard let url = URL(string: endpoint) else {
            throw SynologyError.invalidServerURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encoder.encode(commands)

        let (data, response) = try await urlSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw SynologyError.quickConnectFailed("Unable to contact Synology QuickConnect servers.")
        }

        return try decoder.decode([QCResponseEntry].self, from: data)
    }

    // MARK: - Candidate Generation & Probing

    private func buildDirectCandidates(serverID: String, info: QCResponseEntry) -> [URL] {
        var candidates: [URL] = []
        let extPort = info.service?.extPort.flatMap { $0 > 0 ? $0 : nil } ?? 5001
        let lanPort = info.service?.port.flatMap { $0 > 0 ? $0 : nil } ?? 5001
        let region = info.env?.relayRegion

        // 1. DDNS / FQDN (if configured on the NAS).
        if let ddns = info.server?.ddns, !ddns.isEmpty, ddns != "NULL",
           let url = makeURL(scheme: "https", host: ddns, port: extPort) {
            appendUnique(url, to: &candidates)
        }
        if let fqdn = info.server?.fqdn, !fqdn.isEmpty, fqdn != "NULL",
           let url = makeURL(scheme: "https", host: fqdn, port: extPort) {
            appendUnique(url, to: &candidates)
        }

        // 2. External IP via direct.quickconnect.to wildcard cert.
        if let externalIP = info.server?.external?.ip, !externalIP.isEmpty {
            let dashed = externalIP.replacingOccurrences(of: ".", with: "-")
            let host = "\(dashed).\(serverID).direct.quickconnect.to"
            if let url = makeURL(scheme: "https", host: host, port: extPort) {
                appendUnique(url, to: &candidates)
            }
        }

        // 3. LAN interfaces via direct.quickconnect.to HTTPS and plain HTTP fallback.
        for iface in info.server?.interfaces ?? [] {
            guard let ip = iface.ip, !ip.isEmpty, !ip.contains(":") else { continue }
            let dashed = ip.replacingOccurrences(of: ".", with: "-")
            let directHost = "\(dashed).\(serverID).direct.quickconnect.to"
            if let url = makeURL(scheme: "https", host: directHost, port: lanPort) {
                appendUnique(url, to: &candidates)
            }
        }

        // 4. Regional QuickConnect hostname if present.
        if let region, !region.isEmpty {
            let host = "\(serverID).\(region).quickconnect.to"
            if let url = makeURL(scheme: "https", host: host, port: nil) {
                appendUnique(url, to: &candidates)
            }
        }

        return candidates
    }

    private func isDSMReachable(at baseURL: URL) async -> Bool {
        guard let probeURL = try? SynologyURLBuilder.endpointURL(
            baseURL: baseURL,
            path: "/webman/pingpong.cgi"
        ) else {
            return false
        }

        var request = URLRequest(url: probeURL)
        request.timeoutInterval = 3.5

        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                return false
            }
            if let ping = try? decoder.decode(QCPingPongResponse.self, from: data) {
                return ping.success == true || ping.ezid != nil
            }
            return false
        } catch {
            return false
        }
    }

    private func makeURL(scheme: String, host: String, port: Int?) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        if let port, !(scheme == "https" && port == 443), !(scheme == "http" && port == 80) {
            components.port = port
        }
        return components.url
    }

    private func appendUnique(_ url: URL, to list: inout [URL]) {
        if !list.contains(url) {
            list.append(url)
        }
    }

    // MARK: - Wire Models

    private struct QCCommand: Encodable {
        let version: Int
        let command: String
        let stopWhenError: Bool
        let stopWhenSuccess: Bool
        let id: String
        let serverID: String
        let isGoFile: Bool

        enum CodingKeys: String, CodingKey {
            case version
            case command
            case stopWhenError = "stop_when_error"
            case stopWhenSuccess = "stop_when_success"
            case id
            case serverID
            case isGoFile = "is_gofile"
        }
    }

    private struct QCResponseEntry: Decodable {
        struct Server: Decodable {
            struct External: Decodable {
                let ip: String?
            }
            struct Interface: Decodable {
                let ip: String?
            }
            let ddns: String?
            let fqdn: String?
            let external: External?
            let interfaces: [Interface]?

            enum CodingKeys: String, CodingKey {
                case ddns
                case fqdn
                case external
                case interfaces = "interface"
            }
        }

        struct Service: Decodable {
            let port: Int?
            let extPort: Int?
            let relayDN: String?
            let relayDualstack: String?
            let relayPort: Int?

            enum CodingKeys: String, CodingKey {
                case port
                case extPort = "ext_port"
                case relayDN = "relay_dn"
                case relayDualstack = "relay_dualstack"
                case relayPort = "relay_port"
            }
        }

        struct Env: Decodable {
            let relayRegion: String?
            let controlHost: String?

            enum CodingKeys: String, CodingKey {
                case relayRegion = "relay_region"
                case controlHost = "control_host"
            }
        }

        let errno: Int?
        let sites: [String]?
        let server: Server?
        let service: Service?
        let env: Env?
    }

    private struct QCPingPongResponse: Decodable {
        let success: Bool?
        let ezid: String?
    }
}
