import Foundation

/// HID absolute coordinates are fractions of the current, upright capture.
/// These packets position input; they are not detector observations.
enum AbsolutePointerCommand {
    /// App Group preference. Absolute-capable firmware (nRF52 1.1, ESP32 1.4.x)
    /// cannot run the legacy relative click path, so an unset value means on.
    static let enabledKey = "agentAbsolutePointerEnabled"
    static func isEnabled(_ defaults: UserDefaults?) -> Bool {
        defaults?.object(forKey: enabledKey) as? Bool ?? true
    }

    static func supportsFirmware(_ revision: String?) -> Bool {
#if DEBUG
        if revision == "ESP32S3 1.4.4 lab" { return true } // Composite held-motion experiment.
        if isLabFirmware(revision) { return true }
#endif
        return revision == "ESP32S3 1.5.2 no-sleep" || revision == "ESP32S3 1.5.0 no-sleep" || revision == "ESP32S3 1.4.0 no-sleep" || revision == "ESP32S3 1.4.1 no-sleep" || isNRF52Firmware(revision)
    }
    static func isLabFirmware(_ revision: String?) -> Bool {
        ["ESP32S3 1.4.2 lab", "ESP32S3 1.4.3 lab"].contains(revision ?? "")
    }
    static func isNRF52Firmware(_ revision: String?) -> Bool {
        // nRF52 1.1 adds report 3 and FD42 v3. Old 1.0 builds remain relative.
        guard let revision else { return false }
        return revision.range(of: #"^1\.1\.[0-9]+-[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil
    }
    static func isMouseOnlyFirmware(_ revision: String?, deviceName: String? = nil) -> Bool {
        revision == "ESP32S3 1.4.1 no-sleep" || isLabFirmware(revision) || (isNRF52Firmware(revision) && (deviceName == "AgentRelay2" || deviceName == "AgentRelay"))
    }
    static func hasFixedMouseOnlyProfile(_ revision: String?) -> Bool {
        revision == "ESP32S3 1.4.1 no-sleep" || isLabFirmware(revision)
    }
    static func supportsGeometry(width: Int, height: Int) -> Bool {
        // Any orientation and size: iOS maps absolute input onto the current
        // (rotated, folded or unfolded) display. Measured 40/40 on nRF52 1.1.104
        // folded portrait/landscape and unfolded portrait/landscape.
        // Separate ESP32/iPhone rotation experiments found a stale connection
        // geometry limit until reconnect; retain that evidence in LANDSCAPE_POINTER.md.
        width > 0 && height > 0
    }
    static func hover(x: Double, y: Double, width: Double, height: Double) -> Data? {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              width > 0, height > 0, x >= 0, y >= 0, x <= width, y <= height else { return nil }
        let hx = UInt16((x / width * 32767).rounded())
        let hy = UInt16((y / height * 32767).rounded())
        return Data([0x12, UInt8(hx & 255), UInt8(hx >> 8), UInt8(hy & 255), UInt8(hy >> 8)])
    }

    static func buttons(_ buttons: UInt8) -> Data? {
        guard buttons <= 7 else { return nil }
        return Data([0x13, buttons])
    }

    static func click(x: Double, y: Double, width: Double, height: Double) -> Data? {
        guard var data = hover(x: x, y: y, width: width, height: height) else { return nil }
        data[0] = 0x14
        return data
    }
}
