import Foundation
import Observation

/// `@MainActor @Observable` UI state backing `FilesView` for SAF browsing, MediaStore photo gallery,
/// bounded `NSCache` thumbnails, download folder consent, and transfer progress controls.
@MainActor
@Observable
public final class FileTransferStore {
    public private(set) var authorizedDownloadDirectory: URL?
    public private(set) var safRoots: [SafRootPayload] = []
    public private(set) var selectedRootId: String?
    public private(set) var breadcrumbs: [(entryId: String?, title: String)] = []
    public private(set) var directoryEntries: [FileEntryPayload] = []
    public private(set) var isLoadingDirectory: Bool = false

    public private(set) var photoItems: [PhotoItemPayload] = []
    public private(set) var nextPhotoCursor: String?
    public private(set) var hasMorePhotos: Bool = false
    public var selectedMediaTypeFilter: MediaItemType? = nil
    public private(set) var isLoadingPhotos: Bool = false

    public private(set) var transfers: [TransferStatusSnapshot] = []
    public var conflictPolicy: ConflictPolicy = .rename
    public private(set) var statusBannerMessage: String?

    private let defaults: UserDefaults
    private let thumbnailCache = NSCache<NSString, NSData>()
    private var thumbnailDataRevision: [String: Data] = [:]
    private var inFlightThumbnails: Set<String> = []

    private static let downloadDirDefaultsKey = "macconnect.files.authorizedDownloadDir.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.thumbnailCache.countLimit = 400
        if let savedPath = defaults.string(forKey: Self.downloadDirDefaultsKey), !savedPath.isEmpty {
            let candidate = URL(fileURLWithPath: savedPath).standardizedFileURL
            if FileManager.default.fileExists(atPath: candidate.path) {
                self.authorizedDownloadDirectory = candidate
            }
        }
    }

    public func setAuthorizedDownloadDirectory(_ url: URL?) {
        if let url {
            let std = url.standardizedFileURL
            authorizedDownloadDirectory = std
            defaults.set(std.path, forKey: Self.downloadDirDefaultsKey)
            statusBannerMessage = "Download folder authorized: \(std.lastPathComponent)"
        } else {
            authorizedDownloadDirectory = nil
            defaults.removeObject(forKey: Self.downloadDirDefaultsKey)
        }
    }

    public func updateSafRoots(_ roots: [SafRootPayload]) {
        self.safRoots = roots
        if selectedRootId != nil && !roots.contains(where: { $0.rootId == selectedRootId }) {
            selectedRootId = nil
            breadcrumbs = []
            directoryEntries = []
        }
    }

    public func setLoadingDirectory(_ loading: Bool) {
        isLoadingDirectory = loading
    }

    public func applyDirectoryListing(_ list: FileListResponsePayload, rootName: String, folderName: String?) {
        selectedRootId = list.rootId
        if list.parentEntryId == nil {
            breadcrumbs = [(nil, rootName)]
        } else if let idx = breadcrumbs.firstIndex(where: { $0.entryId == list.parentEntryId }) {
            breadcrumbs = Array(breadcrumbs.prefix(idx + 1))
        } else {
            breadcrumbs.append((list.parentEntryId, folderName ?? "Folder"))
        }
        directoryEntries = list.entries
        isLoadingDirectory = false
    }

    public func setLoadingPhotos(_ loading: Bool) {
        isLoadingPhotos = loading
    }

    public func applyPhotoList(_ response: PhotoListResponsePayload, reset: Bool) {
        if reset {
            photoItems = response.items
        } else {
            let existingIDs = Set(photoItems.map(\.mediaId))
            let newOnes = response.items.filter { !existingIDs.contains($0.mediaId) }
            photoItems.append(contentsOf: newOnes)
        }
        nextPhotoCursor = response.nextCursor
        hasMorePhotos = response.hasMore
        isLoadingPhotos = false
    }

    public func cachedThumbnailData(for mediaId: String) -> Data? {
        thumbnailCache.object(forKey: mediaId as NSString) as Data? ?? thumbnailDataRevision[mediaId]
    }

    public func storeThumbnailData(_ data: Data, for mediaId: String) {
        thumbnailCache.setObject(data as NSData, forKey: mediaId as NSString)
        thumbnailDataRevision[mediaId] = data
    }

    public func shouldStartThumbnailFetch(for mediaId: String) -> Bool {
        guard cachedThumbnailData(for: mediaId) == nil,
              !inFlightThumbnails.contains(mediaId),
              inFlightThumbnails.count < FileTransferValidator.maxConcurrentThumbnails else {
            return false
        }
        inFlightThumbnails.insert(mediaId)
        return true
    }

    public func finishThumbnailFetch(for mediaId: String) {
        inFlightThumbnails.remove(mediaId)
    }

    public func updateTransfers(_ updated: [TransferStatusSnapshot]) {
        transfers = updated
    }

    public func setStatusNotice(_ text: String?) {
        statusBannerMessage = text
    }

    public func clearAllOnRevocation(clearAuthorizedDirectory: Bool = false) {
        safRoots = []
        selectedRootId = nil
        breadcrumbs = []
        directoryEntries = []
        photoItems = []
        nextPhotoCursor = nil
        hasMorePhotos = false
        transfers = []
        inFlightThumbnails.removeAll()
        thumbnailCache.removeAllObjects()
        thumbnailDataRevision.removeAll()
        statusBannerMessage = nil
        if clearAuthorizedDirectory {
            setAuthorizedDownloadDirectory(nil)
        }
    }
}
