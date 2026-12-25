//
//  SynologyPhotosService.swift
//  iSynoPhotosMessages
//

import Foundation
import ImageIO
import OSLog
import UIKit

/// Fetches recent photo metadata, strictly memory-capped downsampled thumbnails,
/// and disk-streamed original downloads from Synology Photos (`SYNO.Foto.*`).
actor SynologyPhotosService {
    private static let logger = Logger(subsystem: "com.rylanminer.iSynoPhotos", category: "Photos")
    private enum Constants {
        /// Strict in-memory budget for decoded thumbnails inside the iMessage extension.
        static let thumbnailCacheByteLimit = 16 * 1024 * 1024 // 16 MB
        static let thumbnailCacheCountLimit = 120
        static let maxConcurrentThumbnailDownloads = 4
        static let attachmentDirectoryName = "iSynoPhotos-Attachments"
        static let defaultThumbnailMaxPixels: CGFloat = 240
    }

    private let authService: SynologyAuthService
    private let urlSession: URLSession
    private let decoder = JSONDecoder()

    private let thumbnailCache = NSCache<NSString, UIImage>()
    private var inFlightThumbnails: [String: Task<UIImage, Error>] = [:]
    private var activeThumbnailDownloads = 0
    private var thumbnailWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        authService: SynologyAuthService,
        urlSession: URLSession = SynologyPhotosService.makeConstrainedSession()
    ) {
        self.authService = authService
        self.urlSession = urlSession
        self.thumbnailCache.totalCostLimit = Constants.thumbnailCacheByteLimit
        self.thumbnailCache.countLimit = Constants.thumbnailCacheCountLimit
    }

    private static func makeConstrainedSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        configuration.urlCache = URLCache(
            memoryCapacity: 4 * 1024 * 1024,   // 4 MB HTTP memory cache
            diskCapacity: 24 * 1024 * 1024     // 24 MB HTTP disk cache
        )
        return URLSession(configuration: configuration)
    }

    // MARK: - Public API

    /// Fetches a page of photo metadata via `SYNO.Foto.Browse.Item` (`method=list`).
    /// Pass `endTime` with `ascending: false` to page older, or `startTime` with `ascending: true` to page newer.
    func fetchRecentPhotos(
        offset: Int = 0,
        limit: Int = 60,
        startTime: TimeInterval? = nil,
        endTime: TimeInterval? = nil,
        ascending: Bool = false
    ) async throws -> SynologyPhotoPage {
        try await withSessionRetry { session in
            var bodyParams: [(String, String)] = [
                ("api", "SYNO.Foto.Browse.Item"),
                ("version", "1"),
                ("method", "list"),
                ("offset", String(offset)),
                ("limit", String(limit)),
                ("type", "photo"),
                ("sort_by", "takentime"),
                ("sort_direction", ascending ? "asc" : "desc"),
                ("additional", "[\"thumbnail\",\"resolution\",\"orientation\"]")
            ]
            if let startTime {
                bodyParams.append(("start_time", String(Int(startTime))))
            }
            if let endTime {
                bodyParams.append(("end_time", String(Int(endTime))))
            }

            let data = try await performEntryPost(bodyParams: bodyParams, session: session, context: "browse")
            let apiResponse = try decoder.decode(SynologyAPIResponse<SynologyBrowseListData>.self, from: data)
            guard apiResponse.success, let listData = apiResponse.data else {
                throw SynologyError.apiError(code: apiResponse.error?.code ?? -1, context: "browse")
            }

            let items = listData.list.map { $0.toPhotoItem() }
            return SynologyPhotoPage(
                items: items,
                hasMore: items.count >= limit,
                rawCount: listData.list.count
            )
        }
    }

    /// Fetches newest-first month/year counts via `SYNO.Foto.Browse.Timeline` (`method=get`).
    func fetchTimelineBuckets() async throws -> [SynologyTimelineBucket] {
        try await withSessionRetry { session in
            let attempts: [[(String, String)]] = [
                [
                    ("api", "SYNO.Foto.Browse.Timeline"),
                    ("version", "2"),
                    ("method", "get"),
                    ("type", "photo"),
                    ("timeline_group_unit", "month")
                ],
                [
                    ("api", "SYNO.Foto.Browse.Timeline"),
                    ("version", "1"),
                    ("method", "get"),
                    ("type", "photo"),
                    ("timeline_group_unit", "month")
                ],
                [
                    ("api", "SYNO.Foto.Browse.Timeline"),
                    ("version", "1"),
                    ("method", "get"),
                    ("type", "photo")
                ]
            ]

            for params in attempts {
                let data = try await performEntryPost(bodyParams: params, session: session, context: "timeline")
                let apiResponse = try decoder.decode(SynologyAPIResponse<SynologyTimelineData>.self, from: data)
                if apiResponse.success, let payload = apiResponse.data {
                    let buckets = payload.toMonthBuckets()
                    if !buckets.isEmpty {
                        Self.logger.info("Loaded \(buckets.count) timeline month buckets")
                        return buckets
                    }
                    if let rawObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let dataDict = rawObject["data"] as? [String: Any] {
                        let keys = dataDict.keys.sorted().joined(separator: ",")
                        Self.logger.info("Timeline succeeded but decoded 0 buckets; data keys: \(keys, privacy: .public)")
                    }
                } else {
                    let code = apiResponse.error?.code ?? -1
                    Self.logger.info("Timeline attempt returned API error \(code)")
                    if code == 105 || code == 106 || code == 107 || code == 119 {
                        throw SynologyError.apiError(code: code, context: "timeline")
                    }
                }
            }

            return []
        }
    }

    private func performEntryPost(
        bodyParams: [(String, String)],
        session: SynologySession,
        context: String
    ) async throws -> Data {
        let primaryBase = session.apiBasePath ?? "/photo/webapi"
        let alternateBase = primaryBase == "/webapi" ? "/photo/webapi" : "/webapi"
        let candidateBases = [primaryBase, alternateBase]

        var lastError: SynologyError?

        for basePath in candidateBases {
            let entryPath = "\(basePath)/entry.cgi"
            var queryItems = [URLQueryItem(name: "_sid", value: session.sid)]
            if let synoToken = session.synoToken, !synoToken.isEmpty {
                queryItems.append(URLQueryItem(name: "SynoToken", value: synoToken))
            }

            let url = try SynologyURLBuilder.endpointURL(
                baseURL: session.serverURL,
                path: entryPath,
                queryItems: queryItems
            )

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            if let synoToken = session.synoToken, !synoToken.isEmpty {
                request.setValue(synoToken, forHTTPHeaderField: "X-SYNO-TOKEN")
            }
            request.httpBody = SynologyURLBuilder.formEncodedBody(bodyParams)

            let (data, response) = try await urlSession.data(for: request)
            if let httpResponse = response as? HTTPURLResponse,
               httpResponse.statusCode == 403 || httpResponse.statusCode == 404 {
                let details = "\(entryPath) on \(session.serverURL.host ?? "NAS")"
                Self.logger.error("\(context, privacy: .public) failed HTTP \(httpResponse.statusCode) at \(details, privacy: .public)")
                lastError = .httpError(httpResponse.statusCode, details: details)
                continue
            }

            try validateHTTPResponse(response, path: entryPath, host: session.serverURL.host)

            if basePath != primaryBase {
                await authService.updateAPIBasePath(basePath)
            }
            return data
        }

        throw lastError ?? SynologyError.invalidResponse
    }

    /// Downloads and downsamples a thumbnail via `SYNO.Foto.Thumbnail`, cached under a strict byte cap.
    func thumbnail(
        for item: SynologyPhotoItem,
        maxPixelSize: CGFloat = 240
    ) async throws -> UIImage {
        let clampedPixels = min(max(maxPixelSize, 64), 400)
        let cacheKey = "\(item.unitId)-\(item.cacheKey ?? "nokey")-\(Int(clampedPixels))"

        if let cached = thumbnailCache.object(forKey: cacheKey as NSString) {
            return cached
        }

        if let existingTask = inFlightThumbnails[cacheKey] {
            return try await existingTask.value
        }

        let task = Task<UIImage, Error> {
            try await self.downloadAndCacheThumbnail(
                for: item,
                cacheKey: cacheKey,
                maxPixelSize: clampedPixels
            )
        }
        inFlightThumbnails[cacheKey] = task

        defer {
            inFlightThumbnails[cacheKey] = nil
        }

        return try await task.value
    }

    /// Streams the full original photo via `SYNO.Foto.Download` directly to a temporary file URL.
    func downloadOriginal(for item: SynologyPhotoItem) async throws -> URL {
        cleanupTemporaryAttachments(olderThan: 10 * 60)

        return try await withSessionRetry { session in
            var queryItems = [
                URLQueryItem(name: "api", value: "SYNO.Foto.Download"),
                URLQueryItem(name: "version", value: "2"),
                URLQueryItem(name: "method", value: "download"),
                URLQueryItem(name: "unit_id", value: "[\(item.unitId)]"),
                URLQueryItem(name: "_sid", value: session.sid)
            ]
            if let synoToken = session.synoToken, !synoToken.isEmpty {
                queryItems.append(URLQueryItem(name: "SynoToken", value: synoToken))
            }

            let url = try SynologyURLBuilder.endpointURL(
                baseURL: session.serverURL,
                path: session.resolvedEntryPath,
                queryItems: queryItems
            )

            var request = URLRequest(url: url)
            if let synoToken = session.synoToken, !synoToken.isEmpty {
                request.setValue(synoToken, forHTTPHeaderField: "X-SYNO-TOKEN")
            }

            let (tempFileURL, response) = try await urlSession.download(for: request)
            do {
                try validateHTTPResponse(response, path: session.resolvedEntryPath, host: session.serverURL.host)
            } catch {
                try? FileManager.default.removeItem(at: tempFileURL)
                throw error
            }

            // Synology returns HTTP 200 with a JSON payload when the session is expired or an API error occurs.
            if let httpResponse = response as? HTTPURLResponse,
               let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
               contentType.contains("application/json") {
                defer { try? FileManager.default.removeItem(at: tempFileURL) }
                let errorData = try Data(contentsOf: tempFileURL)
                if let apiError = try? decoder.decode(SynologyAPIResponse<EmptyPayload>.self, from: errorData),
                   let code = apiError.error?.code {
                    throw SynologyError.apiError(code: code, context: "download")
                }
                throw SynologyError.invalidResponse
            }

            let destinationURL = try makeAttachmentDestinationURL(for: item)
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: tempFileURL, to: destinationURL)
            return destinationURL
        }
    }

    /// Releases cached thumbnail bitmaps and trims the HTTP memory cache (call on memory warnings).
    func clearThumbnailCache() {
        thumbnailCache.removeAllObjects()
        urlSession.configuration.urlCache?.removeAllCachedResponses()
    }

    /// Removes temporary downloaded attachments older than the specified age.
    func cleanupTemporaryAttachments(olderThan maxAgeSeconds: TimeInterval = 0) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(Constants.attachmentDirectoryName, isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let cutoff = Date().addingTimeInterval(-maxAgeSeconds)
        for fileURL in files {
            if maxAgeSeconds <= 0 {
                try? FileManager.default.removeItem(at: fileURL)
                continue
            }
            let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey])
            if let modified = values?.contentModificationDate, modified < cutoff {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    // MARK: - Private Helpers

    private struct EmptyPayload: Decodable, Sendable {}

    private func downloadAndCacheThumbnail(
        for item: SynologyPhotoItem,
        cacheKey: String,
        maxPixelSize: CGFloat
    ) async throws -> UIImage {
        await acquireThumbnailSlot()
        defer { releaseThumbnailSlot() }

        let image = try await withSessionRetry { session in
            var queryItems = [
                URLQueryItem(name: "api", value: "SYNO.Foto.Thumbnail"),
                URLQueryItem(name: "version", value: "2"),
                URLQueryItem(name: "method", value: "get"),
                URLQueryItem(name: "type", value: "unit"),
                URLQueryItem(name: "id", value: String(item.unitId)),
                URLQueryItem(name: "size", value: item.preferredThumbnailSize),
                URLQueryItem(name: "_sid", value: session.sid)
            ]
            if let itemCacheKey = item.cacheKey, !itemCacheKey.isEmpty {
                queryItems.append(URLQueryItem(name: "cache_key", value: itemCacheKey))
            }
            if let synoToken = session.synoToken, !synoToken.isEmpty {
                queryItems.append(URLQueryItem(name: "SynoToken", value: synoToken))
            }

            let url = try SynologyURLBuilder.endpointURL(
                baseURL: session.serverURL,
                path: session.resolvedEntryPath,
                queryItems: queryItems
            )

            var request = URLRequest(url: url)
            if let synoToken = session.synoToken, !synoToken.isEmpty {
                request.setValue(synoToken, forHTTPHeaderField: "X-SYNO-TOKEN")
            }

            let (data, response) = try await urlSession.data(for: request)
            try validateHTTPResponse(response, path: session.resolvedEntryPath, host: session.serverURL.host)

            if let httpResponse = response as? HTTPURLResponse,
               let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
               contentType.contains("application/json") {
                let apiResponse = try decoder.decode(SynologyAPIResponse<EmptyPayload>.self, from: data)
                throw SynologyError.apiError(code: apiResponse.error?.code ?? -1, context: "thumbnail")
            }

            guard let downsampled = Self.downsampleImage(data: data, maxPixelSize: maxPixelSize) else {
                throw SynologyError.imageDecodingFailed
            }
            return downsampled
        }

        let cost = Self.estimatedBitmapBytes(of: image)
        thumbnailCache.setObject(image, forKey: cacheKey as NSString, cost: cost)
        return image
    }

    private func withSessionRetry<T: Sendable>(
        _ operation: (SynologySession) async throws -> T
    ) async throws -> T {
        guard let session = await authService.currentSession() else {
            throw SynologyError.notAuthenticated
        }

        do {
            return try await operation(session)
        } catch let error as SynologyError where error.isSessionExpired {
            let refreshedSession = try await authService.reauthenticateIfPossible()
            return try await operation(refreshedSession)
        }
    }

    private func validateHTTPResponse(_ response: URLResponse, path: String? = nil, host: String? = nil) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw SynologyError.invalidResponse
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            let details: String?
            if let path {
                details = "\(path) on \(host ?? "NAS")"
            } else {
                details = nil
            }
            throw SynologyError.httpError(httpResponse.statusCode, details: details)
        }
    }

    private func makeAttachmentDestinationURL(for item: SynologyPhotoItem) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(Constants.attachmentDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let safeName = SynologyURLBuilder.sanitizeFilename(item.filename)
        let uniqueName = "\(UUID().uuidString)-\(safeName)"
        return directory.appendingPathComponent(uniqueName, isDirectory: false)
    }

    private func acquireThumbnailSlot() async {
        if activeThumbnailDownloads < Constants.maxConcurrentThumbnailDownloads {
            activeThumbnailDownloads += 1
            return
        }
        await withCheckedContinuation { continuation in
            thumbnailWaiters.append(continuation)
        }
    }

    private func releaseThumbnailSlot() {
        if !thumbnailWaiters.isEmpty {
            let next = thumbnailWaiters.removeFirst()
            next.resume()
        } else {
            activeThumbnailDownloads = max(0, activeThumbnailDownloads - 1)
        }
    }

    /// Uses ImageIO to decode directly at thumbnail resolution so full-size images never enter RAM.
    private static func downsampleImage(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            return nil
        }

        return UIImage(cgImage: cgImage)
    }

    private static func estimatedBitmapBytes(of image: UIImage) -> Int {
        guard let cgImage = image.cgImage else {
            return Int(image.size.width * image.size.height * 4)
        }
        return cgImage.bytesPerRow * cgImage.height
    }
}
