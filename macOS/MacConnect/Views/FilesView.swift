import AppKit
import SwiftUI

/// Native Phase 8 Files & Photos view: SAF Folder browser, MediaStore Photo Gallery, explicit NSOpenPanel consent,
/// and live chunked Transfer Queue with Pause / Resume / Cancel / Retry.
public struct FilesView: View {
    @Bindable public var coordinator: AppCoordinator
    @State private var selectedTab: FilesTab = .folders
    @State private var selectedPhotoIDs: Set<String> = []
    @State private var previewedPhoto: PhotoItemPayload?

    private enum FilesTab: String, CaseIterable {
        case folders = "SAF Folders"
        case photos = "Photos & Videos"
    }

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        let store = coordinator.fileTransferStore
        VStack(alignment: .leading, spacing: 14) {
            headerCard(store: store)

            if let notice = store.statusBannerMessage {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }

            Picker("Section", selection: $selectedTab) {
                ForEach(FilesTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 320)

            switch selectedTab {
            case .folders:
                foldersSection(store: store)
            case .photos:
                photosSection(store: store)
            }

            if !store.transfers.isEmpty {
                transferQueueSection(store: store)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: $previewedPhoto) { item in
            photoPreviewSheet(item: item, store: store)
        }
    }

    private func headerCard(store: FileTransferStore) -> some View {
        @Bindable var bindableStore = store
        return HStack(spacing: 14) {
            Image(systemName: "folder.badge.person.crop")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 48, height: 48)
                .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text("Files & Photo Transfer")
                    .font(.title2.bold())
                Text(
                    store.authorizedDownloadDirectory.map { "Download Destination: \($0.path)" }
                        ?? "No Mac download folder authorized yet — select a folder before downloading."
                )
                .font(.caption)
                .foregroundStyle(store.authorizedDownloadDirectory == nil ? .orange : .secondary)
                .lineLimit(1)
            }

            Spacer()

            Picker("Collision", selection: $bindableStore.conflictPolicy) {
                Text("Rename Duplicates").tag(ConflictPolicy.rename)
                Text("Skip Existing").tag(ConflictPolicy.skip)
                Text("Overwrite").tag(ConflictPolicy.overwrite)
                Text("Fail on Conflict").tag(ConflictPolicy.fail)
            }
            .frame(maxWidth: 185)

            Button("Authorize Download Folder…") {
                coordinator.authorizeDownloadDirectory()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func foldersSection(store: FileTransferStore) -> some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Authorized Phone Folders (SAF)")
                        .font(.headline)
                    Spacer()
                    if let currentRoot = store.selectedRootId {
                        Button("Upload Files…") {
                            let targetId = store.breadcrumbs.last?.entryId ?? currentRoot
                            coordinator.uploadFilesToAndroid(targetParentEntryId: targetId)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!coordinator.connectionState.isConnected)
                    }
                }

                if store.safRoots.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No Android SAF folders authorized yet.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text("Open MacConnect Companion on your Android device and tap 'Add SAF Folder' to share a folder explicitly.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 12)
                    Spacer()
                } else {
                    List(store.safRoots) { root in
                        Button {
                            Task { await coordinator.browseSafDirectory(rootId: root.rootId, parentEntryId: nil, folderName: root.displayName) }
                        } label: {
                            Label(root.displayName, systemImage: "folder.fill")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, 3)
                    }
                    .listStyle(.inset)
                }
            }
            .frame(minWidth: 210, maxWidth: 270)
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 8) {
                if !store.breadcrumbs.isEmpty, let rootId = store.selectedRootId {
                    HStack(spacing: 6) {
                        ForEach(Array(store.breadcrumbs.enumerated()), id: \.offset) { idx, crumb in
                            if idx > 0 { Text("›").foregroundStyle(.secondary) }
                            Button(crumb.title) {
                                Task { await coordinator.browseSafDirectory(rootId: rootId, parentEntryId: crumb.entryId, folderName: crumb.title) }
                            }
                            .buttonStyle(.link)
                        }
                        Spacer()
                        if store.isLoadingDirectory {
                            ProgressView().controlSize(.small)
                        }
                    }
                }

                if store.directoryEntries.isEmpty {
                    Spacer()
                    Text(store.selectedRootId == nil ? "Select an authorized phone folder on the left to browse." : "This folder is empty.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                    Spacer()
                } else {
                    List(store.directoryEntries) { entry in
                        HStack(spacing: 10) {
                            Image(systemName: entry.isDirectory ? "folder.fill" : "doc.fill")
                                .foregroundStyle(entry.isDirectory ? .blue : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .font(.body)
                                Text(entry.isDirectory ? "Folder" : ByteCountFormatter.string(fromByteCount: entry.sizeBytes, countStyle: .file))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if entry.isDirectory, let rootId = store.selectedRootId {
                                Button("Open") {
                                    Task { await coordinator.browseSafDirectory(rootId: rootId, parentEntryId: entry.entryId, folderName: entry.name) }
                                }
                                .buttonStyle(.bordered)
                            } else {
                                Button("Download") {
                                    Task { await coordinator.downloadSafEntry(entry) }
                                }
                                .buttonStyle(.bordered)
                                .disabled(!coordinator.connectionState.isConnected || store.authorizedDownloadDirectory == nil)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .listStyle(.inset)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func photosSection(store: FileTransferStore) -> some View {
        @Bindable var bindableStore = store
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Picker("Filter", selection: $bindableStore.selectedMediaTypeFilter) {
                    Text("All Media").tag(MediaItemType?.none)
                    Text("Photos").tag(Optional(MediaItemType.image))
                    Text("Videos").tag(Optional(MediaItemType.video))
                }
                .frame(maxWidth: 160)

                Button(store.isLoadingPhotos ? "Loading…" : "Refresh Gallery") {
                    Task { await coordinator.loadPhotos(reset: true) }
                }
                .buttonStyle(.bordered)
                .disabled(!coordinator.connectionState.isConnected || store.isLoadingPhotos)

                if !selectedPhotoIDs.isEmpty {
                    Button("Download Selected (\(selectedPhotoIDs.count))") {
                        let items = store.photoItems.filter { selectedPhotoIDs.contains($0.mediaId) }
                        Task { await coordinator.downloadPhotos(items) }
                        selectedPhotoIDs.removeAll()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!coordinator.connectionState.isConnected || store.authorizedDownloadDirectory == nil || selectedPhotoIDs.count > FileTransferValidator.maxBatchPhotoCount)
                }

                Spacer()

                if store.hasMorePhotos {
                    Button("Load More") {
                        Task { await coordinator.loadPhotos(reset: false) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isLoadingPhotos)
                }
            }

            if store.photoItems.isEmpty {
                VStack(spacing: 8) {
                    Text("No photos loaded yet.")
                        .font(.headline)
                    Text("Grant Gallery access on Android and click Refresh Gallery, or use 'Send Photos' on your phone to push selected items directly.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 10)], spacing: 10) {
                        ForEach(store.photoItems) { item in
                            photoTile(item: item, store: store)
                        }
                    }
                }
            }
        }
    }

    private func photoTile(item: PhotoItemPayload, store: FileTransferStore) -> some View {
        let isSelected = selectedPhotoIDs.contains(item.mediaId)
        return VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if let thumbData = store.cachedThumbnailData(for: item.mediaId),
                       let nsImg = NSImage(data: thumbData) {
                        Image(nsImage: nsImg)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Rectangle()
                            .fill(.quaternary)
                            .overlay {
                                Image(systemName: item.mediaType == .video ? "video.fill" : "photo")
                                    .foregroundStyle(.secondary)
                            }
                    }
                }
                .frame(height: 110)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                Button {
                    if isSelected {
                        selectedPhotoIDs.remove(item.mediaId)
                    } else if selectedPhotoIDs.count < FileTransferValidator.maxBatchPhotoCount {
                        selectedPhotoIDs.insert(item.mediaId)
                    }
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.white)
                        .shadow(radius: 2)
                }
                .buttonStyle(.plain)
                .padding(6)
            }
            .onTapGesture {
                previewedPhoto = item
            }
            .task {
                await coordinator.ensureThumbnailLoaded(for: item.mediaId)
            }

            Text(item.displayName)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Text(ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
        )
    }

    private func transferQueueSection(store: FileTransferStore) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Transfer Queue (\(store.transfers.count))")
                .font(.headline)
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(store.transfers) { tx in
                        HStack(spacing: 10) {
                            Image(systemName: tx.direction == .upload ? "arrow.up.circle" : "arrow.down.circle")
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tx.fileName)
                                    .font(.subheadline.weight(.medium))
                                Text("\(tx.state.rawValue) • \(ByteCountFormatter.string(fromByteCount: tx.bytesTransferred, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: tx.totalBytes, countStyle: .file))" + (tx.errorCode.map { " • \($0)" } ?? ""))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                ProgressView(value: tx.totalBytes > 0 ? Double(tx.bytesTransferred) / Double(tx.totalBytes) : (tx.state == .completed ? 1.0 : 0.0))
                            }
                            Spacer()
                            if tx.state == .inProgress {
                                Button("Pause") { coordinator.controlTransfer(tx.transferId, action: .pause) }
                                    .buttonStyle(.bordered)
                            } else if tx.state == .paused || tx.state == .failed {
                                Button("Resume") { coordinator.controlTransfer(tx.transferId, action: .resume) }
                                    .buttonStyle(.bordered)
                            }
                            if tx.state == .queued || tx.state == .inProgress || tx.state == .paused {
                                Button("Cancel") { coordinator.controlTransfer(tx.transferId, action: .cancel) }
                                    .buttonStyle(.bordered)
                            }
                        }
                        .padding(8)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
            .frame(maxHeight: 150)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func photoPreviewSheet(item: PhotoItemPayload, store: FileTransferStore) -> some View {
        VStack(spacing: 14) {
            Text(item.displayName).font(.headline)
            if let data = store.cachedThumbnailData(for: item.mediaId), let img = NSImage(data: data) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 420, maxHeight: 360)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            Text("\(item.mediaType.rawValue.uppercased()) • \(item.width)x\(item.height) • \(ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file))")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Close") { previewedPhoto = nil }
                    .buttonStyle(.bordered)
                Button("Download Full Resolution") {
                    Task { await coordinator.downloadPhotos([item]) }
                    previewedPhoto = nil
                }
                .buttonStyle(.borderedProminent)
                .disabled(!coordinator.connectionState.isConnected || store.authorizedDownloadDirectory == nil)
            }
        }
        .padding(20)
        .frame(minWidth: 460, minHeight: 360)
    }
}
