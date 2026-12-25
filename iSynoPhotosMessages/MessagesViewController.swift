//
//  MessagesViewController.swift
//  iSynoPhotosMessages
//
//  Created by Rylan Miner on 12/25/26.
//

import Messages
import SwiftUI
import UIKit

class MessagesViewController: MSMessagesAppViewController {
    private let viewModel = SynologyPickerViewModel()
    private var hostingController: UIHostingController<SynologyPickerRootView>?

    override func viewDidLoad() {
        super.viewDidLoad()
        embedPickerView()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        viewModel.clearMemoryCache()
    }

    // MARK: - Conversation Handling

    override func willBecomeActive(with conversation: MSConversation) {
        super.willBecomeActive(with: conversation)
        viewModel.presentationStyle = presentationStyle
    }

    override func didResignActive(with conversation: MSConversation) {
        super.didResignActive(with: conversation)
        viewModel.clearMemoryCache()
    }

    override func willTransition(to presentationStyle: MSMessagesAppPresentationStyle) {
        super.willTransition(to: presentationStyle)
        viewModel.presentationStyle = presentationStyle
    }

    override func didTransition(to presentationStyle: MSMessagesAppPresentationStyle) {
        super.didTransition(to: presentationStyle)
        viewModel.presentationStyle = presentationStyle
    }

    // MARK: - Setup

    private func embedPickerView() {
        let rootView = SynologyPickerRootView(
            viewModel: viewModel,
            onSelectPhoto: { [weak self] item in
                self?.insertPhoto(item)
            },
            onRequestPresentationStyle: { [weak self] style in
                self?.requestPresentationStyle(style)
            }
        )

        let hosting = UIHostingController(rootView: rootView)
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)

        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        hosting.didMove(toParent: self)
        hostingController = hosting
    }

    // MARK: - Attachment Insertion

    private func insertPhoto(_ item: SynologyPhotoItem) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let fileURL = await self.viewModel.downloadOriginalAttachment(for: item) else {
                return
            }

            guard let conversation = self.activeConversation else {
                try? FileManager.default.removeItem(at: fileURL)
                self.viewModel.finishInsertingAttachment(
                    error: SynologyError.attachmentInsertFailed("No active conversation.")
                )
                return
            }

            let viewModel = self.viewModel
            conversation.insertAttachment(fileURL, withAlternateFilename: item.filename) { error in
                // Clean up immediately only on failure; stale files are pruned on subsequent downloads.
                if error != nil {
                    try? FileManager.default.removeItem(at: fileURL)
                }
                Task { @MainActor in
                    viewModel.finishInsertingAttachment(error: error)
                }
            }
        }
    }
}
