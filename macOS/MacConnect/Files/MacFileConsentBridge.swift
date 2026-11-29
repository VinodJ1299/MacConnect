import AppKit
import Foundation

@MainActor
public protocol MacFileConsentBridgeProtocol: AnyObject {
    func chooseDownloadDirectory() -> URL?
    func pickFilesToUpload() -> [URL]
}

/// Explicit user-consent file and folder selection via `NSOpenPanel`. Never touches local files implicitly.
@MainActor
public final class SystemMacFileConsentBridge: MacFileConsentBridgeProtocol {
    public init() {}

    public func chooseDownloadDirectory() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Choose MacConnect Download Folder"
        panel.message = "Files and photos downloaded from your Android device will be saved only inside this folder."
        panel.prompt = "Authorize Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    public func pickFilesToUpload() -> [URL] {
        let panel = NSOpenPanel()
        panel.title = "Select Files to Send to Android"
        panel.prompt = "Send to Phone"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }
}

/// Deterministic in-memory consent bridge for XCTest.
@MainActor
public final class InMemoryMacFileConsentBridge: MacFileConsentBridgeProtocol {
    public var nextDownloadDirectory: URL?
    public var nextUploadFiles: [URL] = []

    public init(nextDownloadDirectory: URL? = nil, nextUploadFiles: [URL] = []) {
        self.nextDownloadDirectory = nextDownloadDirectory
        self.nextUploadFiles = nextUploadFiles
    }

    public func chooseDownloadDirectory() -> URL? {
        nextDownloadDirectory
    }

    public func pickFilesToUpload() -> [URL] {
        nextUploadFiles
    }
}
