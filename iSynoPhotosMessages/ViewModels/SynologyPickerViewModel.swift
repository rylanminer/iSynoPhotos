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
    private(set) var isAuthenticated = false
    private(set) var insertingPhotoID: Int?
    private(set) var photos: [SynologyPhotoItem] = []

    var presentationStyle: MSMessagesAppPresentationStyle = .compact
    var errorMessage: String?
    var statusMessage: String?
    var requiresTwoFactorCode = false

    private let authService: SynologyAuthService
    private let photosService: SynologyPhotosService
    private var hasAttemptedRestore = false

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
        await authService.logout()
        await photosService.clearThumbnailCache()
        await photosService.cleanupTemporaryAttachments()
        isAuthenticated = false
        requiresTwoFactorCode = false
        photos = []
        errorMessage = nil
        statusMessage = nil
    }

    func loadRecentPhotos(limit: Int = 60) async {
        guard isAuthenticated else { return }
        errorMessage = nil
        isLoadingPhotos = true
        defer { isLoadingPhotos = false }

        do {
            photos = try await photosService.fetchRecentPhotos(offset: 0, limit: limit)
        } catch let error as SynologyError {
            if error.isSessionExpired {
                isAuthenticated = false
            }
            errorMessage = error.localizedDescription
        } catch {
            errorMessage = error.localizedDescription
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
