import Foundation
import Network

/// Represents a Bonjour service discovered on the local Wi-Fi network (not yet paired or connected).
public struct DiscoveredEndpoint: Identifiable, Equatable, Sendable {
    public let id: String
    public let serviceName: String
    public let serviceType: String
    public let domain: String
    public let interfaceName: String?

    public init(
        id: String,
        serviceName: String,
        serviceType: String,
        domain: String,
        interfaceName: String? = nil
    ) {
        self.id = id
        self.serviceName = serviceName
        self.serviceType = serviceType
        self.domain = domain
        self.interfaceName = interfaceName
    }
}

/// Current status of local network discovery and Wi-Fi path availability.
public enum DiscoveryState: Equatable, Sendable {
    case idle
    case browsing
    case localNetworkPermissionPending
    case unavailable(reason: String)
    case failed(reason: String)
}

public protocol DiscoveryServiceProtocol: AnyObject, Sendable {
    func startBrowsing(
        onResults: @escaping @Sendable ([DiscoveredEndpoint]) -> Void,
        onStateChange: @escaping @Sendable (DiscoveryState) -> Void
    )
    func stopBrowsing()
}

/// Bonjour / mDNS discovery service backed by Apple `Network.framework` (`NWBrowser` + `NWPathMonitor`).
public final class BonjourDiscoveryService: DiscoveryServiceProtocol, @unchecked Sendable {
    public static let companionServiceType = "_macconnect._tcp"

    private let serviceType: String
    private let queue = DispatchQueue(label: "com.macconnect.discovery")
    private let logger: AppLogger
    private let lock = NSLock()
    private var browser: NWBrowser?
    private var pathMonitor: NWPathMonitor?

    public init(serviceType: String = companionServiceType, logger: AppLogger = .shared) {
        self.serviceType = serviceType
        self.logger = logger
    }

    public func startBrowsing(
        onResults: @escaping @Sendable ([DiscoveredEndpoint]) -> Void,
        onStateChange: @escaping @Sendable (DiscoveryState) -> Void
    ) {
        stopBrowsing()

        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            if path.status != .satisfied {
                self.logger.log(.warning, category: "Discovery", "Wi-Fi interface is not satisfied")
                onStateChange(.unavailable(reason: "Wi-Fi is disconnected or unavailable."))
            }
        }
        monitor.start(queue: queue)

        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let descriptor = NWBrowser.Descriptor.bonjour(type: serviceType, domain: "local.")
        let newBrowser = NWBrowser(for: descriptor, using: parameters)

        newBrowser.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.logger.log(.info, category: "Discovery", "NWBrowser ready for \(self.serviceType)")
                onStateChange(.browsing)
            case .waiting(let error):
                self.logger.log(.warning, category: "Discovery", "NWBrowser waiting: \(error.localizedDescription)")
                if case .posix(let code) = error, code == .EPERM {
                    onStateChange(.localNetworkPermissionPending)
                } else {
                    onStateChange(.unavailable(reason: error.localizedDescription))
                }
            case .failed(let error):
                self.logger.log(.error, category: "Discovery", "NWBrowser failed: \(error.localizedDescription)")
                onStateChange(.failed(reason: error.localizedDescription))
            case .cancelled:
                onStateChange(.idle)
            case .setup:
                break
            @unknown default:
                break
            }
        }

        newBrowser.browseResultsChangedHandler = { results, _ in
            let endpoints: [DiscoveredEndpoint] = results.compactMap { result in
                guard case let .service(name, type, domain, interface) = result.endpoint else {
                    return nil
                }
                return DiscoveredEndpoint(
                    id: "\(name)|\(type)|\(domain)",
                    serviceName: name,
                    serviceType: type,
                    domain: domain,
                    interfaceName: interface?.name
                )
            }
            onResults(endpoints)
        }

        lock.lock()
        self.pathMonitor = monitor
        self.browser = newBrowser
        lock.unlock()

        newBrowser.start(queue: queue)
    }

    public func stopBrowsing() {
        lock.lock()
        let activeBrowser = browser
        let activeMonitor = pathMonitor
        browser = nil
        pathMonitor = nil
        lock.unlock()

        activeBrowser?.cancel()
        activeMonitor?.cancel()
    }
}
