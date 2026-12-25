//
//  SynologyModels.swift
//  iSynoPhotosMessages
//

import Foundation

struct SynologyCredentials: Codable, Sendable, Equatable {
    let serverURL: URL
    let username: String
    let password: String
    /// Optional QuickConnect ID (e.g. `my-nas`) so future re-authentication can re-resolve the tunnel.
    let quickConnectID: String?

    init(serverURL: URL, username: String, password: String, quickConnectID: String? = nil) {
        self.serverURL = serverURL
        self.username = username
        self.password = password
        self.quickConnectID = quickConnectID
    }
}

struct SynologySession: Codable, Sendable, Equatable {
    let serverURL: URL
    let username: String
    let sid: String
    /// API base path discovered during login (`/photo/webapi` or `/webapi`).
    let apiBasePath: String?
    /// CSRF token returned by DSM 7 when `enable_syno_token=yes` is requested.
    let synoToken: String?

    var resolvedEntryPath: String {
        let base = (apiBasePath ?? "/photo/webapi").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "/\(base)/entry.cgi"
    }

    init(
        serverURL: URL,
        username: String,
        sid: String,
        apiBasePath: String? = "/photo/webapi",
        synoToken: String? = nil
    ) {
        self.serverURL = serverURL
        self.username = username
        self.sid = sid
        self.apiBasePath = apiBasePath
        self.synoToken = synoToken
    }
}

struct SynologyPhotoItem: Identifiable, Hashable, Sendable {
    let id: Int
    let unitId: Int
    let filename: String
    let filesize: Int64
    let takenDate: Date?
    let cacheKey: String?
    let width: Int?
    let height: Int?
    let preferredThumbnailSize: String

    init(
        id: Int,
        unitId: Int,
        filename: String,
        filesize: Int64,
        takenDate: Date?,
        cacheKey: String?,
        width: Int?,
        height: Int?,
        preferredThumbnailSize: String
    ) {
        self.id = id
        self.unitId = unitId
        self.filename = filename
        self.filesize = filesize
        self.takenDate = takenDate
        self.cacheKey = cacheKey
        self.width = width
        self.height = height
        self.preferredThumbnailSize = preferredThumbnailSize
    }
}

struct SynologyAPIResponse<Payload: Decodable & Sendable>: Decodable, Sendable {
    let success: Bool
    let data: Payload?
    let error: SynologyAPIErrorPayload?
}

struct SynologyAPIErrorPayload: Decodable, Sendable {
    let code: Int
}

struct SynologyAuthData: Decodable, Sendable {
    let sid: String
    let synotoken: String?
}

struct SynologyBrowseListData: Decodable, Sendable {
    let list: [SynologyRawPhotoItem]
}

struct SynologyRawPhotoItem: Decodable, Sendable {
    struct Additional: Decodable, Sendable {
        struct Thumbnail: Decodable, Sendable {
            let unitId: Int?
            let cacheKey: String?
            let sm: String?
            let m: String?

            enum CodingKeys: String, CodingKey {
                case unitId = "unit_id"
                case cacheKey = "cache_key"
                case sm
                case m
            }
        }

        struct Resolution: Decodable, Sendable {
            let width: Int?
            let height: Int?
        }

        let thumbnail: Thumbnail?
        let resolution: Resolution?
    }

    let id: Int
    let filename: String
    let filesize: Int64?
    let time: TimeInterval?
    let type: String?
    let additional: Additional?

    func toPhotoItem() -> SynologyPhotoItem {
        let thumbnail = additional?.thumbnail
        let resolvedSize: String
        if thumbnail?.m == "ready" {
            resolvedSize = "m"
        } else if thumbnail?.sm == "ready" {
            resolvedSize = "sm"
        } else {
            resolvedSize = "m"
        }

        return SynologyPhotoItem(
            id: id,
            unitId: thumbnail?.unitId ?? id,
            filename: filename,
            filesize: filesize ?? 0,
            takenDate: time.map { Date(timeIntervalSince1970: $0) },
            cacheKey: thumbnail?.cacheKey,
            width: additional?.resolution?.width,
            height: additional?.resolution?.height,
            preferredThumbnailSize: resolvedSize
        )
    }
}

enum SynologyError: LocalizedError, Sendable {
    case invalidServerURL
    case notAuthenticated
    case invalidResponse
    case httpError(Int, details: String? = nil)
    case apiError(code: Int, context: String)
    case imageDecodingFailed
    case twoFactorRequired
    case keychainFailure(OSStatus)
    case attachmentInsertFailed(String)
    case quickConnectFailed(String)

    var isSessionExpired: Bool {
        if case let .apiError(code, _) = self {
            return code == 105 || code == 106 || code == 107 || code == 119
        }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return "Enter a valid Synology NAS URL (for example, https://nas.local:5001)."
        case .notAuthenticated:
            return "Please sign in to your Synology NAS."
        case .invalidResponse:
            return "Received an unexpected response from the Synology NAS."
        case let .httpError(statusCode, details):
            if let details, !details.isEmpty {
                return "NAS returned HTTP error \(statusCode) (\(details))."
            }
            return "NAS returned HTTP error \(statusCode)."
        case let .apiError(code, context):
            return Self.describeAPICode(code, context: context)
        case .imageDecodingFailed:
            return "Unable to decode image data from the Synology NAS."
        case .twoFactorRequired:
            return "Two-factor authentication is required. Enter your 6-digit OTP code."
        case let .keychainFailure(status):
            return "Keychain error (\(status))."
        case let .attachmentInsertFailed(message):
            return "Could not insert photo into conversation: \(message)"
        case let .quickConnectFailed(message):
            return message
        }
    }

    private static func describeAPICode(_ code: Int, context: String) -> String {
        switch code {
        case 105, 106, 107, 119:
            return "Your Synology session expired. Please sign in again."
        case 400 where context == "auth":
            return "Invalid username or password."
        case 401 where context == "auth":
            return "This Synology account is disabled."
        case 402 where context == "auth":
            return "Permission denied for Synology Photos."
        case 403 where context == "auth":
            return "Two-factor authentication code required."
        case 404 where context == "auth":
            return "Invalid two-factor authentication code."
        case 406 where context == "auth":
            return "Two-factor authentication is enforced on this account."
        case 407 where context == "auth":
            return "Access blocked by Synology Auto Block."
        default:
            return "Synology API error \(code) during \(context)."
        }
    }
}

enum SynologyURLBuilder {
    private static let formAllowedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func normalizeServerURL(_ rawValue: String) throws -> URL {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SynologyError.invalidServerURL
        }

        let withScheme: String
        if trimmed.contains("://") {
            withScheme = trimmed
        } else {
            withScheme = "https://\(trimmed)"
        }

        guard var components = URLComponents(string: withScheme),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            throw SynologyError.invalidServerURL
        }

        components.scheme = scheme
        while components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        components.query = nil
        components.fragment = nil

        guard let url = components.url else {
            throw SynologyError.invalidServerURL
        }
        return url
    }

    static func endpointURL(baseURL: URL, path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw SynologyError.invalidServerURL
        }
        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let relativePath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = basePath.isEmpty ? "/\(relativePath)" : "/\(basePath)/\(relativePath)"
        components.queryItems = queryItems.isEmpty ? nil : queryItems

        guard let url = components.url else {
            throw SynologyError.invalidServerURL
        }
        return url
    }

    static func formEncodedBody(_ parameters: [(String, String)]) -> Data {
        let encoded = parameters.map { key, value in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: formAllowedCharacters) ?? key
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: formAllowedCharacters) ?? value
            return "\(encodedKey)=\(encodedValue)"
        }
        return Data(encoded.joined(separator: "&").utf8)
    }

    static func sanitizeFilename(_ filename: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let parts = filename.components(separatedBy: invalid)
        let joined = parts.joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? "photo.jpg" : joined
    }
}
