//
//  SynologyPhotoGridView.swift
//  iSynoPhotosMessages
//

import Messages
import SwiftUI

struct SynologyPickerRootView: View {
    @Bindable var viewModel: SynologyPickerViewModel
    let onSelectPhoto: (SynologyPhotoItem) -> Void
    let onRequestPresentationStyle: (MSMessagesAppPresentationStyle) -> Void

    var body: some View {
        Group {
            if viewModel.isRestoringSession {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Connecting to Synology Photos…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.isAuthenticated {
                SynologyPhotoGridView(
                    viewModel: viewModel,
                    onSelectPhoto: onSelectPhoto,
                    onRequestPresentationStyle: onRequestPresentationStyle
                )
            } else {
                SynologyLoginView(
                    viewModel: viewModel,
                    onRequestPresentationStyle: onRequestPresentationStyle
                )
            }
        }
        .background(Color(.systemBackground))
        .task {
            await viewModel.restoreSessionIfNeeded()
        }
    }
}

struct SynologyPhotoGridView: View {
    @Bindable var viewModel: SynologyPickerViewModel
    let onSelectPhoto: (SynologyPhotoItem) -> Void
    let onRequestPresentationStyle: (MSMessagesAppPresentationStyle) -> Void

    private var isExpanded: Bool {
        viewModel.presentationStyle == .expanded
    }

    private let expandedColumns = [
        GridItem(.flexible(), spacing: 4),
        GridItem(.flexible(), spacing: 4),
        GridItem(.flexible(), spacing: 4)
    ]

    private let compactRows = [
        GridItem(.flexible(), spacing: 4),
        GridItem(.flexible(), spacing: 4)
    ]

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            if let bannerText = viewModel.errorMessage ?? viewModel.statusMessage {
                let isError = viewModel.errorMessage != nil
                HStack(spacing: 6) {
                    if viewModel.insertingPhotoID != nil {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(bannerText)
                        .font(.caption)
                        .lineLimit(2)
                        .foregroundStyle(isError ? .red : .secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(isError ? Color.red.opacity(0.1) : Color.secondary.opacity(0.08))
                .task(id: viewModel.statusMessage) {
                    await viewModel.dismissStatusAfterDelay()
                }
            }

            Divider()

            content
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Text("Synology Photos")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)

            if let jumpBucket = viewModel.activeJumpBucket {
                Button {
                    Task {
                        await viewModel.clearDateJump()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(jumpBucket.shortLabel)
                            .monospacedDigit()
                        Image(systemName: "xmark.circle.fill")
                    }
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
                .accessibilityLabel("Back to latest photos")
            }

            Spacer()

            Button {
                Task {
                    await viewModel.loadRecentPhotos()
                }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .disabled(viewModel.isLoadingPhotos)
            .accessibilityLabel("Refresh photos")

            Button {
                onRequestPresentationStyle(isExpanded ? .compact : .expanded)
            } label: {
                Image(systemName: isExpanded
                      ? "arrow.down.right.and.arrow.up.left"
                      : "arrow.up.left.and.arrow.down.right")
            }
            .accessibilityLabel(isExpanded ? "Compact view" : "Expand view")

            Button {
                Task {
                    await viewModel.signOut()
                }
            } label: {
                Image(systemName: "rectangle.portrait.and.arrow.right")
            }
            .accessibilityLabel("Sign out")
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.isLoadingPhotos && viewModel.photos.isEmpty {
            VStack(spacing: 8) {
                ProgressView()
                Text("Loading recent photos…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.photos.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text("No photos found")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Reload") {
                    Task {
                        await viewModel.loadRecentPhotos()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isExpanded {
            let showScrubber = !viewModel.timelineBuckets.isEmpty
            ZStack(alignment: .trailing) {
                ScrollViewReader { proxy in
                    ScrollView {
                        Color.clear
                            .frame(height: 0)
                            .id("grid-top")

                        if viewModel.hasMoreNewer {
                            Button {
                                Task {
                                    await viewModel.loadNewerPage()
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    if viewModel.isLoadingNewerPage {
                                        ProgressView()
                                            .controlSize(.small)
                                        Text("Loading newer photos…")
                                    } else {
                                        Image(systemName: "arrow.up")
                                        Text("Load newer photos")
                                    }
                                }
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.secondary.opacity(0.1), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(viewModel.isLoadingNewerPage)
                            .padding(.top, 8)
                            .padding(.bottom, 4)
                            .padding(.trailing, showScrubber ? 32 : 0)
                        }

                        LazyVGrid(columns: expandedColumns, spacing: 4) {
                            ForEach(viewModel.photos) { item in
                                photoButton(for: item, size: nil)
                                    .id(item.id)
                                    .onAppear {
                                        viewModel.loadNextPageIfNeeded(currentItem: item)
                                    }
                            }
                        }
                        .padding(.leading, 4)
                        .padding(.vertical, 4)
                        .padding(.trailing, showScrubber ? 36 : 4)

                        if viewModel.isLoadingNextPage {
                            ProgressView()
                                .padding(.vertical, 16)
                        }
                    }
                    .scrollIndicators(showScrubber ? .hidden : .automatic)
                    .refreshable {
                        if viewModel.hasMoreNewer {
                            await viewModel.loadNewerPage()
                        } else {
                            await viewModel.loadRecentPhotos()
                        }
                    }
                    .onChange(of: viewModel.scrollToTopToken) { _, _ in
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo("grid-top", anchor: .top)
                        }
                    }
                    .onChange(of: viewModel.scrollRestoreAnchor) { _, anchor in
                        guard let anchor else { return }
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            proxy.scrollTo(anchor.photoID, anchor: .top)
                        }
                    }
                }

                if showScrubber {
                    TimelineScrubberView(
                        buckets: viewModel.timelineBuckets,
                        activeBucketID: viewModel.activeJumpBucket?.id,
                        onSelectBucket: { bucket in
                            Task {
                                await viewModel.jumpToBucket(bucket)
                            }
                        }
                    )
                    .padding(.vertical, 8)
                    .padding(.trailing, 4)
                }
            }
        } else {
            GeometryReader { geometry in
                let rowHeight = max(72, (geometry.size.height - 12) / 2)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHGrid(rows: compactRows, spacing: 4) {
                        ForEach(viewModel.photos) { item in
                            photoButton(for: item, size: rowHeight)
                                .onAppear {
                                    viewModel.loadNextPageIfNeeded(currentItem: item)
                                }
                        }

                        if viewModel.isLoadingNextPage {
                            ProgressView()
                                .frame(width: 44, height: rowHeight)
                        }
                    }
                    .padding(4)
                }
            }
        }
    }

    private func photoButton(for item: SynologyPhotoItem, size: CGFloat?) -> some View {
        Button {
            onSelectPhoto(item)
        } label: {
            PhotoThumbnailCell(
                item: item,
                isInserting: viewModel.insertingPhotoID == item.id,
                loadThumbnail: {
                    try await viewModel.thumbnail(for: item, maxPixelSize: isExpanded ? 280 : 200)
                }
            )
            .frame(width: size, height: size)
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .disabled(viewModel.insertingPhotoID != nil)
        .accessibilityLabel(item.filename)
    }
}

private struct PhotoThumbnailCell: View {
    let item: SynologyPhotoItem
    let isInserting: Bool
    let loadThumbnail: () async throws -> UIImage

    @State private var image: UIImage?
    @State private var didFail = false

    var body: some View {
        // Use a 1:1 placeholder as the sizing base so images never distort or overflow their cell.
        Color.secondary.opacity(0.15)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else if didFail {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .overlay {
                if isInserting {
                    ZStack {
                        Color.black.opacity(0.35)
                        ProgressView()
                            .tint(.white)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .task(id: item.id) {
                if image != nil { return }
                do {
                    let loaded = try await loadThumbnail()
                    image = loaded
                    didFail = false
                } catch is CancellationError {
                    // Cell scrolled out of view.
                } catch {
                    didFail = true
                }
            }
    }
}
