import Foundation
import SwiftUI

/// Primary sidebar sections required by MacConnect Phase 3 foundation.
public enum NavigationSection: String, CaseIterable, Identifiable, Sendable {
    case dashboard
    case notifications
    case files
    case screenMirroring
    case calls
    case clipboard
    case device
    case settings

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .dashboard: return "Dashboard"
        case .notifications: return "Notifications"
        case .files: return "Files"
        case .screenMirroring: return "Screen Mirroring"
        case .calls: return "Calls"
        case .clipboard: return "Clipboard"
        case .device: return "Device"
        case .settings: return "Settings"
        }
    }

    public var symbolName: String {
        switch self {
        case .dashboard: return "gauge.with.dots.needle.bottom.50percent"
        case .notifications: return "bell.badge"
        case .files: return "folder"
        case .screenMirroring: return "iphone.and.arrow.forward"
        case .calls: return "phone"
        case .clipboard: return "doc.on.clipboard"
        case .device: return "iphone"
        case .settings: return "gearshape"
        }
    }

    public var shortcutKey: KeyEquivalent {
        switch self {
        case .dashboard: return "1"
        case .notifications: return "2"
        case .files: return "3"
        case .screenMirroring: return "4"
        case .calls: return "5"
        case .clipboard: return "6"
        case .device: return "7"
        case .settings: return "8"
        }
    }

    public var featurePhaseNote: String {
        switch self {
        case .dashboard: return "Active in Phase 3 Foundation"
        case .notifications: return "Implemented in Phase 6"
        case .files: return "Implemented in Phase 8"
        case .screenMirroring: return "Implemented in Phase 9"
        case .calls: return "Implemented in Phase 11 (Levels 1 & 2 only)"
        case .clipboard: return "Implemented in Phase 7"
        case .device: return "Implemented in Phase 10"
        case .settings: return "Active in Phase 3 Foundation"
        }
    }
}
