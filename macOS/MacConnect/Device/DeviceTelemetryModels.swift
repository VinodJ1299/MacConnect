import Foundation

/// Power source reported by Android `BatteryManager` (`shared/schemas/battery.schema.json`).
public enum ChargeSource: String, Codable, Equatable, Sendable {
    case none
    case ac
    case usb
    case wireless
    case unknown

    public var displayName: String {
        switch self {
        case .none: return "On Battery"
        case .ac: return "AC Adapter"
        case .usb: return "USB"
        case .wireless: return "Wireless"
        case .unknown: return "Unknown"
        }
    }
}

/// Battery health status reported by Android `BatteryManager` (`shared/schemas/battery.schema.json`).
public enum BatteryHealthStatus: String, Codable, Equatable, Sendable {
    case good
    case overheat
    case dead
    case overVoltage = "over_voltage"
    case cold
    case unknown

    public var displayName: String {
        switch self {
        case .good: return "Good"
        case .overheat: return "Overheating"
        case .dead: return "Depleted / Dead"
        case .overVoltage: return "Over Voltage"
        case .cold: return "Cold"
        case .unknown: return "Unknown"
        }
    }
}

/// Validated battery and radio telemetry matching `shared/schemas/battery.schema.json`.
public struct BatteryTelemetryPayload: Codable, Equatable, Sendable {
    public static let minValidTimestampMs: Int64 = 1_700_000_000_000

    public let levelPercent: Int
    public let isCharging: Bool
    public let chargeSource: ChargeSource
    public let batteryHealth: BatteryHealthStatus
    public let temperatureCelsius: Double?
    public let voltageMv: Int?
    public let powerSaveMode: Bool
    public let wifiConnected: Bool
    public let wifiRssiDbm: Int?
    public let wifiLinkSpeedMbps: Int?
    public let sampledAtMs: Int64

    public init(
        levelPercent: Int,
        isCharging: Bool,
        chargeSource: ChargeSource,
        batteryHealth: BatteryHealthStatus,
        temperatureCelsius: Double? = nil,
        voltageMv: Int? = nil,
        powerSaveMode: Bool,
        wifiConnected: Bool,
        wifiRssiDbm: Int? = nil,
        wifiLinkSpeedMbps: Int? = nil,
        sampledAtMs: Int64
    ) {
        self.levelPercent = levelPercent
        self.isCharging = isCharging
        self.chargeSource = chargeSource
        self.batteryHealth = batteryHealth
        self.temperatureCelsius = temperatureCelsius
        self.voltageMv = voltageMv
        self.powerSaveMode = powerSaveMode
        self.wifiConnected = wifiConnected
        self.wifiRssiDbm = wifiRssiDbm
        self.wifiLinkSpeedMbps = wifiLinkSpeedMbps
        self.sampledAtMs = sampledAtMs
    }

    /// Validates required bounds from `battery.schema.json`, returning `nil` for malformed payloads
    /// and stripping out-of-range optional sensor fields gracefully.
    public func validated() -> BatteryTelemetryPayload? {
        guard (0...100).contains(levelPercent) else { return nil }
        guard sampledAtMs >= Self.minValidTimestampMs else { return nil }
        let safeTemp = temperatureCelsius.flatMap { ($0.isFinite && (-40.0...100.0).contains($0)) ? $0 : nil }
        let safeVoltage = voltageMv.flatMap { (0...20_000).contains($0) ? $0 : nil }
        let safeRssi = wifiRssiDbm.flatMap { (-127...0).contains($0) ? $0 : nil }
        let safeSpeed = wifiLinkSpeedMbps.flatMap { (0...20_000).contains($0) ? $0 : nil }
        return BatteryTelemetryPayload(
            levelPercent: levelPercent,
            isCharging: isCharging,
            chargeSource: chargeSource,
            batteryHealth: batteryHealth,
            temperatureCelsius: safeTemp,
            voltageMv: safeVoltage,
            powerSaveMode: powerSaveMode,
            wifiConnected: wifiConnected,
            wifiRssiDbm: safeRssi,
            wifiLinkSpeedMbps: safeSpeed,
            sampledAtMs: sampledAtMs
        )
    }
}

/// Extended static system specifications pushed via `POST /v1/device/system-profile`.
public struct DeviceSystemProfilePayload: Codable, Equatable, Sendable {
    public let buildNumber: String
    public let securityPatchLevel: String
    public let screenWidthPx: Int
    public let screenHeightPx: Int
    public let screenDensityDpi: Int

    public init(
        buildNumber: String,
        securityPatchLevel: String,
        screenWidthPx: Int,
        screenHeightPx: Int,
        screenDensityDpi: Int
    ) {
        self.buildNumber = buildNumber
        self.securityPatchLevel = securityPatchLevel
        self.screenWidthPx = screenWidthPx
        self.screenHeightPx = screenHeightPx
        self.screenDensityDpi = screenDensityDpi
    }

    public func validated() -> DeviceSystemProfilePayload? {
        let trimmedBuild = buildNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPatch = securityPatchLevel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBuild.isEmpty, trimmedBuild.count <= 128 else { return nil }
        guard !trimmedPatch.isEmpty, trimmedPatch.count <= 64 else { return nil }
        guard screenWidthPx >= 0, screenHeightPx >= 0, screenDensityDpi >= 0 else { return nil }
        return DeviceSystemProfilePayload(
            buildNumber: trimmedBuild,
            securityPatchLevel: trimmedPatch,
            screenWidthPx: screenWidthPx,
            screenHeightPx: screenHeightPx,
            screenDensityDpi: screenDensityDpi
        )
    }
}
