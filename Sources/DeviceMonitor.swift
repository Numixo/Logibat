import Foundation
import IOKit.hid

/// Watches Logitech vendor (HID++) interfaces and reports when a rescan is worthwhile:
/// a receiver or Bluetooth device appearing or disappearing, a paired device switching
/// on or off, or a battery event. It never reads battery levels itself; `scanBatteries` does.
/// Only vendor usage pages are opened, never pointer or key input.
final class DeviceMonitor {
    /// Called on the main thread when something may have changed.
    var onChange: (() -> Void)?
    /// Called on the main thread when `listening` may have changed.
    var onListeningChange: (() -> Void)?

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var opened = false
    private var receivers: Set<IOHIDDevice> = []
    private var armed: Set<IOHIDDevice> = []
    private let trace = ProcessInfo.processInfo.arguments.contains("--trace")

    /// True when every attached receiver reports connects and disconnects, so polling can slow down.
    /// Bluetooth devices need nothing extra: macOS reports their removal directly.
    var listening: Bool { opened && receivers.isSubset(of: armed) }

    func start() {
        let pages = [0xFF00, 0xFF43].map { [kIOHIDVendorIDKey: 0x046D, kIOHIDPrimaryUsagePageKey: $0] }
        IOHIDManagerSetDeviceMatchingMultiple(manager, pages as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            DeviceMonitor.from(context)?.attached(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            DeviceMonitor.from(context)?.removed(device)
        }, context)
        IOHIDManagerRegisterInputReportCallback(manager, { context, result, sender, _, _, report, length in
            guard result == kIOReturnSuccess, let sender else { return }
            let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
            DeviceMonitor.from(context)?.received(Array(UnsafeBufferPointer(start: report, count: length)), from: device)
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        opened = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess
        log("open \(opened)")
        onListeningChange?()
    }

    /// Receivers can lose their notification flag across sleep; ask again.
    /// Treat them as unarmed until a reply confirms the flag, so a lost reply
    /// falls back to the short poll instead of trusting stale state.
    func rearm() {
        armed.removeAll()
        onListeningChange?()
        receivers.forEach(requestFlags)
    }

    private static func from(_ context: UnsafeMutableRawPointer?) -> DeviceMonitor? {
        context.map { Unmanaged<DeviceMonitor>.fromOpaque($0).takeUnretainedValue() }
    }

    private func attached(_ device: IOHIDDevice) {
        // Same filter as scanBatteries: only interfaces that accept long HID++ reports.
        let output = (IOHIDDeviceGetProperty(device, kIOHIDMaxOutputReportSizeKey as CFString) as? NSNumber)?.intValue ?? 0
        guard output >= 20 else { return }
        let name = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? ""
        log("attached \(name)")
        if isReceiver(name) {
            receivers.insert(device)
            requestFlags(device)
        }
        onListeningChange?()
        onChange?()
    }

    private func removed(_ device: IOHIDDevice) {
        receivers.remove(device)
        armed.remove(device)
        log("removed \(IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "")")
        onListeningChange?()
        onChange?()
    }

    /// HID++ 1.0 GET_REGISTER 0x00 (notification flags). The reply is handled in `received`.
    private func requestFlags(_ device: IOHIDDevice) {
        send([0x10, 0xFF, 0x81, 0x00, 0, 0, 0], to: device)
    }

    private func received(_ bytes: [UInt8], from device: IOHIDDevice) {
        guard bytes.count >= 7 else { return }
        // Receiver register traffic: our flag read and write, or an error for either.
        if bytes[0] == 0x10 && bytes[1] == 0xFF {
            switch (bytes[2], bytes[3], bytes[4]) {
            case (0x81, 0x00, _) where bytes[5] & 0x01 != 0, (0x80, 0x00, _):
                setArmed(device, true)
            case (0x81, 0x00, _):
                // Keep existing flags and add wireless (connect/disconnect) notifications.
                send([0x10, 0xFF, 0x80, 0x00, bytes[4], bytes[5] | 0x01, bytes[6]], to: device)
            case (0x8F, 0x80, 0x00), (0x8F, 0x81, 0x00):
                setArmed(device, false)
            default:
                break
            }
            return
        }
        // HID++ 1.0 device connection (0x41) or disconnection (0x40) notification.
        let connection = bytes[2] == 0x40 || bytes[2] == 0x41
        // HID++ 2.0 event: software ID 0, in a long report or, for short payloads such as
        // Battery Status (0x1000), a short one. Replies to our scans carry 8...14. Sub IDs
        // 0x80 and up are register replies or errors (0xFF), not events.
        let event = (bytes[0] == 0x10 || bytes[0] == 0x11) && bytes[2] < 0x80 && bytes[3] & 0x0F == 0
        guard connection || event else { return }
        log("event " + bytes.prefix(8).map { String(format: "%02X", $0) }.joined(separator: " "))
        onChange?()
    }

    private func setArmed(_ device: IOHIDDevice, _ isArmed: Bool) {
        if isArmed { armed.insert(device) } else { armed.remove(device) }
        log("receiver notifications \(isArmed ? "on" : "unavailable")")
        onListeningChange?()
    }

    private func send(_ report: [UInt8], to device: IOHIDDevice) {
        let result = report.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(report[0]), $0.baseAddress!, report.count)
        }
        if result != kIOReturnSuccess { setArmed(device, false) }
    }

    private func log(_ message: String) {
        if trace { print("monitor:", message) }
    }
}
