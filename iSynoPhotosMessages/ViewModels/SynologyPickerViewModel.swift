//
//  SynologyPickerViewModel.swift
//  iSynoPhotosMessages
//

import Foundation
import Messages
import Observation
import UIKit

@Observable
@MainActor
final class SynologyPickerViewModel {
    private(set) var isRestoringSession = false
    private(set) var isAuthenticating = false
    private(set) var isLoadingPhotos = false
    private(set) var isLoadingNextPage = false
    private(set) var isLoadingNewerPage = false
    private(set) var isAuthenticated = false
    private(set) var insertingPhotoID: Int?
    private(set) var photos: [SynologyPhotoItem] = []
    private(set) var timelineBuckets: [SynologyTimelineBucket] = []
    private(set) var activeJumpBucket: SynologyTimelineBucket?
    private(set) var hasMorePhotos = true
    private(set) var hasMoreNewer = false
    var scrollToTopToken = 0
    var scrollRestoreAnchor: SynologyScrollAnchor?

    var presentationStyle: MSMessagesAppPresentationStyle = .compact
    var errorMessage: String?
    var statusMessage: String?
    var requiresTwoFactorCode = false

    private let authService: SynologyAuthService
    private let photosService: SynologyPhotosService
    private let pageSize = 60
    private var hasAttemptedRestore = false
    private var nextOffset = 0
    private var newerOffset = 0
    private var newerStartTime: TimeInterval?
    private var loadedPhotoIDs = Set<Int>()
    private var loadGeneration = 0
    private var scrollAnchorToken = 0
    private var nextPageTask: Task<Void, Never>?
    private var newerPageTask: Task<Void, Never>?
    private var timelineTask: Task<Void, Never>?

    init(
        authService: SynologyAuthService = SynologyAuthService(),
        photosService: SynologyPhotosService? = nil
    ) {
        self.authService = authService
        self.photosService = photosService ?? SynologyPhotosService(authService: authService)
    }

    func restoreSessionIfNeeded() async {
        guard !hasAttemptedRestore else { return }
        hasAttemptedRestore = true
        isRestoringSession = true
        defer { isRestoringSession = false }

        do {
            if let _ = try await authService.restoreSession() {
                isAuthenticated = true
                await loadRecentPhotos()
            } else {
                isAuthenticated = false
            }
        } catch let error as SynologyError {
            isAuthenticated = false
            if case .twoFactorRequired = error {
                requiresTwoFactorCode = true
            }
            errorMessage = error.localizedDescription
        } catch {
            isAuthenticated = false
            errorMessage = error.localizedDescription
        }
    }

    func signIn(serverURL: String, username: String, password: String, otpCode: String) async {
        errorMessage = nil
        statusMessage = nil
        isAuthenticating = true
        defer { isAuthenticating = false }

        do {
            _ = try await authService.login(
                serverURLRaw: serverURL,
                username: username,
                password: password,
                otpCode: otpCode.isEmpty ? nil : otpCode
            )
            requiresTwoFactorCode = false
            isAuthenticated = true
            await loadRecentPhotos()
        } catch let error as SynologyError {
            if case .twoFactorRequired = error {
                requiresTwoFactorCode = true
            }
            errorMessage = error.localizedDescription
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func signOut() async {
        nextPageTask?.cancel()
        nextPageTask = nil
        newerPageTask?.cancel()
        newerPageTask = nil
        timelineTask?.cancel()
        timelineTask = nil
        loadGeneration += 1

        await authService.logout()
        await photosService.clearThumbnailCache()
        await photosService.cleanupTemporaryAttachments()
        isAuthenticated = false
        requiresTwoFactorCode = false
        photos = []
        loadedPhotoIDs.removeAll()
        timelineBuckets = []
        activeJumpBucket = nil
        nextOffset = 0
        newerOffset = 0
        newerStartTime = nil
        hasMorePhotos = true
        hasMoreNewer = false
        isLoadingNextPage = false
        isLoadingNewerPage = false
        scrollRestoreAnchor = nil
        errorMessage = nil
        statusMessage = nil
    }

    func loadRecentPhotos(limit: Int = 60) async {
        guard isAuthenticated else { return }
        activeJumpBucket = nil
        await reloadFromStart(limit: limit, endTime: nil, hasNewer: false, refreshTimeline: true)
    }

    /// Option B+ jump: loads photos starting at the end of `bucket`'s month so you can
    /// scroll down into older months and pull up / tap "Load newer" into newer months.
    func jumpToBucket(_ bucket: SynologyTimelineBucket) async {
        guard isAuthenticated else { return }
        activeJumpBucket = bucket
        let isNewestBucket = timelineBuckets.first?.id == bucket.id
        await reloadFromStart(
            limit: pageSize,
            endTime: bucket.endTimestamp,
            hasNewer: !isNewestBucket,
            refreshTimeline: false
        )
    }

    func clearDateJump() async {
        guard activeJumpBucket != nil else { return }
        await loadRecentPhotos(limit: pageSize)
    }

    /// Loads the next batch of newer photos above the current jump point and keeps the viewport anchored.
    func loadNewerPage() async {
        guard isAuthenticated,
              !isLoadingPhotos,
              !isLoadingNewerPage,
              hasMoreNewer,
              let startTime = newerStartTime else {
            return
        }

        let generation = loadGeneration
        let offset = newerOffset
        let anchorID = photos.first?.id
        isLoadingNewerPage = true

        defer {
            if loadGeneration == generation {
                isLoadingNewerPage = false
            }
        }

        do {
            let page = try await photosService.fetchRecentPhotos(
                offset: offset,
                limit: pageSize,
                startTime: startTime,
                ascending: true
            )
            guard !Task.isCancelled, loadGeneration == generation else { return }
            prependNewerPage(page, anchorID: anchorID)
        } catch is CancellationError {
            return
        } catch let error as SynologyError {
            guard loadGeneration == generation else { return }
            if error.isSessionExpired {
                isAuthenticated = false
            }
            errorMessage = error.localizedDescription
        } catch {
            guard loadGeneration == generation else { return }
            errorMessage = error.localizedDescription
        }
    }

    func loadNextPageIfNeeded(currentItem: SynologyPhotoItem) {
        guard isAuthenticated,
              !isLoadingPhotos,
              !isLoadingNextPage,
              hasMorePhotos else {
            return
        }

        let thresholdIndex = max(0, photos.count - 12)
        guard let currentIndex = photos.firstIndex(where: { $0.id == currentItem.id }),
              currentIndex >= thresholdIndex else {
            return
        }

        let generation = loadGeneration
        let offset = nextOffset
        let endTime = activeJumpBucket?.endTimestamp
        isLoadingNextPage = true

        nextPageTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.loadGeneration == generation {
                    self.isLoadingNextPage = false
                    self.nextPageTask = nil
                }
            }

            do {
                let page = try await self.photosService.fetchRecentPhotos(
                    offset: offset,
                    limit: self.pageSize,
                    endTime: endTime
                )
                guard !Task.isCancelled, self.loadGeneration == generation else { return }
                self.appendPage(page)
            } catch is CancellationError {
                return
            } catch let error as SynologyError {
                guard self.loadGeneration == generation else { return }
                if error.isSessionExpired {
                    self.isAuthenticated = false
                }
                self.errorMessage = error.localizedDescription
            } catch {
                guard self.loadGeneration == generation else { return }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func reloadFromStart(
        limit: Int,
        endTime: TimeInterval?,
        hasNewer: Bool,
        refreshTimeline: Bool
    ) async {
        nextPageTask?.cancel()
        nextPageTask = nil
        newerPageTask?.cancel()
        newerPageTask = nil
        loadGeneration += 1
        let generation = loadGeneration

        errorMessage = nil
        isLoadingPhotos = true
        isLoadingNextPage = false
        isLoadingNewerPage = false
        nextOffset = 0
        newerOffset = 0
        newerStartTime = hasNewer ? endTime.map { $0 + 1 } : nil
        hasMorePhotos = true
        hasMoreNewer = hasNewer
        loadedPhotoIDs.removeAll()
        photos = []
        scrollRestoreAnchor = nil
        scrollToTopToken += 1

        if refreshTimeline {
            loadTimeline()
        }

        defer {
            if loadGeneration == generation {
                isLoadingPhotos = false
            }
        }

        do {
            let page = try await photosService.fetchRecentPhotos(
                offset: 0,
                limit: limit,
                endTime: endTime,
                ascending: false
            )
            guard !Task.isCancelled, loadGeneration == generation else { return }
            appendPage(page)
        } catch is CancellationError {
            return
        } catch let error as SynologyError {
            guard loadGeneration == generation else { return }
            if error.isSessionExpired {
                isAuthenticated = false
            }
            errorMessage = error.localizedDescription
        } catch {
            guard loadGeneration == generation else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func prependNewerPage(_ page: SynologyPhotoPage, anchorID: Int?) {
        // Newer pages come back oldest→newest (`ascending: true`); reverse to keep grid newest→oldest.
        var prepended: [SynologyPhotoItem] = []
        prepended.reserveCapacity(page.items.count)

        for item in page.items.reversed() where loadedPhotoIDs.insert(item.id).inserted {
            prepended.append(item)
        }

        newerOffset += page.rawCount
        hasMoreNewer = page.hasMore && page.rawCount > 0

        if !prepended.isEmpty {
            photos.insert(contentsOf: prepended, at: 0)
            if let anchorID {
                scrollAnchorToken += 1
                scrollRestoreAnchor = SynologyScrollAnchor(photoID: anchorID, token: scrollAnchorToken)
            }
        }
    }

    private func appendPage(_ page: SynologyPhotoPage) {
        var newItems: [SynologyPhotoItem] = []
        newItems.reserveCapacity(page.items.count)

        for item in page.items where loadedPhotoIDs.insert(item.id).inserted {
            newItems.append(item)
        }

        photos.append(contentsOf: newItems)
        nextOffset += page.rawCount
        hasMorePhotos = page.hasMore && page.rawCount > 0
    }

    private func loadTimeline() {
        timelineTask?.cancel()
        timelineTask = Task { [weak self] in
            guard let self else { return }
            do {
                let buckets = try await self.photosService.fetchTimelineBuckets()
                guard !Task.isCancelled, self.isAuthenticated else { return }
                self.timelineBuckets = buckets
            } catch {
                // Gracefully degrade: keep infinite scroll active even if timeline isn't available.
            }
        }
    }

    func thumbnail(for item: SynologyPhotoItem, maxPixelSize: CGFloat = 240) async throws -> UIImage {
        try await photosService.thumbnail(for: item, maxPixelSize: maxPixelSize)
    }

    func downloadOriginalAttachment(for item: SynologyPhotoItem) async -> URL? {
        guard insertingPhotoID == nil else { return nil }
        errorMessage = nil
        statusMessage = "Downloading \(item.filename)…"
        insertingPhotoID = item.id

        do {
            let fileURL = try await photosService.downloadOriginal(for: item)
            return fileURL
        } catch let error as SynologyError {
            insertingPhotoID = nil
            statusMessage = nil
            if error.isSessionExpired {
                isAuthenticated = false
            }
            errorMessage = error.localizedDescription
            return nil
        } catch {
            insertingPhotoID = nil
            statusMessage = nil
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func finishInsertingAttachment(error: Error?) {
        insertingPhotoID = nil
        if let error {
            statusMessage = nil
            errorMessage = SynologyError.attachmentInsertFailed(error.localizedDescription).localizedDescription
        } else {
            statusMessage = "Photo added to message."
        }
    }

    func clearMemoryCache() {
        Task {
            await photosService.clearThumbnailCache()
        }
    }

    func dismissStatusAfterDelay() async {
        guard statusMessage != nil, insertingPhotoID == nil else { return }
        try? await Task.sleep(for: .seconds(2))
        if insertingPhotoID == nil {
            statusMessage = nil
        }
    }

    func savedLoginDefaults() async -> (serverURL: String, username: String) {
        let credentials = await authService.savedCredentials()
        return (
            serverURL: credentials?.quickConnectID ?? credentials?.serverURL.absoluteString ?? "",
            username: credentials?.username ?? ""
        )
    }
}
