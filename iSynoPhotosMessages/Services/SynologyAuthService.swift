//
//  SynologyAuthService.swift
//  iSynoPhotosMessages
//

import Foundation
import OSLog

/// Authenticates against Synology Photos (`/photo/webapi/auth.cgi` via `SYNO.API.Auth`)
/// and persists credentials and the `sid` session token in the shared Keychain.
actor SynologyAuthService {
    private static let logger = Logger(subsystem: "com.rylanminer.iSynoPhotos", category: "Auth")
    private let keychainStore: SynologyKeychainStoring
    private let quickConnectService: SynologyQuickConnectService
    private let urlSession: URLSession
    private var cachedSession: SynologySession?
    private let decoder = JSONDecoder()

    init(
        keychainStore: SynologyKeychainStoring = SynologyKeychainStore(),
        quickConnectService: SynologyQuickConnectService = SynologyQuickConnectService(),
        urlSession: URLSession = SynologyAuthService.makeDefaultSession()
    ) {
        self.keychainStore = keychainStore
        self.quickConnectService = quickConnectService
        self.urlSession = urlSession
    }

    private static func makeDefaultSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }

    func savedCredentials() -> SynologyCredentials? {
        try? keychainStore.loadCredentials()
    }

    func currentSession() -> SynologySession? {
        if let cachedSession {
            return cachedSession
        }
        if let stored = try? keychainStore.loadSession() {
            cachedSession = stored
            return stored
        }
        return nil
    }

    /// Restores an existing session from Keychain or re-authenticates using stored credentials.
    func restoreSession() async throws -> SynologySession? {
        if let existing = currentSession() {
            return existing
        }
        guard let credentials = try keychainStore.loadCredentials() else {
            return nil
        }
        return try await login(credentials: credentials, otpCode: nil)
    }

    /// Logs in via POST `/photo/webapi/auth.cgi` (`SYNO.API.Auth`, `method=login`, `format=sid`).
    /// Accepts either a direct NAS URL or a QuickConnect ID / `*.quickconnect.to` address.
    @discardableResult
    func login(
        serverURLRaw: String,
        username: String,
        password: String,
        otpCode: String? = nil
    ) async throws -> SynologySession {
        let quickConnectID = SynologyQuickConnectService.extractQuickConnectID(from: serverURLRaw)
        let resolvedURL: URL
        if let quickConnectID {
            resolvedURL = try await quickConnectService.resolveServerURL(for: quickConnectID)
        } else {
            resolvedURL = try SynologyURLBuilder.normalizeServerURL(serverURLRaw)
        }

        let credentials = SynologyCredentials(
            serverURL: resolvedURL,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password,
            quickConnectID: quickConnectID
        )
        return try await login(credentials: credentials, otpCode: otpCode)
    }

    @discardableResult
    func login(
        credentials: SynologyCredentials,
        otpCode: String? = nil
    ) async throws -> SynologySession {
        var parameters: [(String, String)] = [
            ("api", "SYNO.API.Auth"),
            ("version", "6"),
            ("method", "login"),
            ("account", credentials.username),
            ("passwd", credentials.password),
            ("session", "Photos"),
            ("format", "sid"),
            ("enable_syno_token", "yes")
        ]

        if let otp = otpCode?.trimmingCharacters(in: .whitespacesAndNewlines), !otp.isEmpty {
            parameters.append(("otp_code", otp))
        }

        // Try /photo/webapi/auth.cgi first, then fall back to DSM portal /webapi paths
        // (needed on DSM 7 + QuickConnect when the /photo Login Portal alias isn't configured).
        let candidates: [(authPath: String, apiBasePath: String)] = [
            ("/photo/webapi/auth.cgi", "/photo/webapi"),
            ("/webapi/entry.cgi", "/webapi"),
            ("/webapi/auth.cgi", "/webapi")
        ]

        var lastHTTPError: Int?
        var apiResponse: SynologyAPIResponse<SynologyAuthData>?
        var resolvedBasePath = "/photo/webapi"

        for candidate in candidates {
            let url = try SynologyURLBuilder.endpointURL(
                baseURL: credentials.serverURL,
                path: candidate.authPath
            )

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = SynologyURLBuilder.formEncodedBody(parameters)

            let (data, response) = try await urlSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw SynologyError.invalidResponse
            }

            if httpResponse.statusCode == 403 || httpResponse.statusCode == 404 {
                Self.logger.info("Auth path \(candidate.authPath, privacy: .public) returned HTTP \(httpResponse.statusCode) on \(credentials.serverURL.host ?? "unknown", privacy: .public)")
                lastHTTPError = httpResponse.statusCode
                continue
            }

            guard (200...299).contains(httpResponse.statusCode) else {
                throw SynologyError.httpError(
                    httpResponse.statusCode,
                    details: "\(candidate.authPath) on \(credentials.serverURL.host ?? "NAS")"
                )
            }

            apiResponse = try decoder.decode(SynologyAPIResponse<SynologyAuthData>.self, from: data)
            resolvedBasePath = candidate.apiBasePath
            Self.logger.info("Auth succeeded via \(candidate.authPath, privacy: .public) on \(credentials.serverURL.host ?? "unknown", privacy: .public)")
            break
        }

        guard let apiResponse else {
            throw SynologyError.httpError(
                lastHTTPError ?? 403,
                details: "auth on \(credentials.serverURL.host ?? "NAS")"
            )
        }

        guard apiResponse.success, let authData = apiResponse.data else {
            let code = apiResponse.error?.code ?? -1
            if code == 403 || code == 406 {
                throw SynologyError.twoFactorRequired
            }
            throw SynologyError.apiError(code: code, context: "auth")
        }

        let session = SynologySession(
            serverURL: credentials.serverURL,
            username: credentials.username,
            sid: authData.sid,
            apiBasePath: resolvedBasePath,
            synoToken: authData.synotoken
        )

        try keychainStore.saveCredentials(credentials)
        try keychainStore.saveSession(session)
        cachedSession = session
        return session
    }

    /// Updates the cached session's discovered API base path (`/photo/webapi` vs `/webapi`).
    func updateAPIBasePath(_ apiBasePath: String) {
        guard let session = currentSession(), session.apiBasePath != apiBasePath else { return }
        let updated = SynologySession(
            serverURL: session.serverURL,
            username: session.username,
            sid: session.sid,
            apiBasePath: apiBasePath,
            synoToken: session.synoToken
        )
        cachedSession = updated
        try? keychainStore.saveSession(updated)
    }

    /// Attempts a silent re-login using saved Keychain credentials when a `sid` expires.
    func reauthenticateIfPossible() async throws -> SynologySession {
        cachedSession = nil
        try? keychainStore.deleteSession()

        guard let credentials = try keychainStore.loadCredentials() else {
            throw SynologyError.notAuthenticated
        }

        // Re-resolve QuickConnect tunnel in case the previous relay/IP changed.
        if let quickConnectID = credentials.quickConnectID {
            let refreshedURL = try await quickConnectService.resolveServerURL(for: quickConnectID)
            let updatedCredentials = SynologyCredentials(
                serverURL: refreshedURL,
                username: credentials.username,
                password: credentials.password,
                quickConnectID: quickConnectID
            )
            return try await login(credentials: updatedCredentials, otpCode: nil)
        }

        return try await login(credentials: credentials, otpCode: nil)
    }

    /// Logs out remotely (best effort) and removes the stored credentials and session from Keychain.
    func logout() async {
        if let session = currentSession(),
           let url = try? SynologyURLBuilder.endpointURL(
               baseURL: session.serverURL,
               path: "\(session.apiBasePath ?? "/photo/webapi")/auth.cgi",
               queryItems: [
                   URLQueryItem(name: "api", value: "SYNO.API.Auth"),
                   URLQueryItem(name: "version", value: "6"),
                   URLQueryItem(name: "method", value: "logout"),
                   URLQueryItem(name: "session", value: "Photos"),
                   URLQueryItem(name: "_sid", value: session.sid)
               ]
           ) {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            _ = try? await urlSession.data(for: request)
        }

        cachedSession = nil
        try? keychainStore.deleteSession()
        try? keychainStore.deleteCredentials()
    }
}
