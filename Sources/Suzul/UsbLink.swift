// How a capture card is plugged in: its USB link speed and the hubs between it and the Mac. A card that falls back
// to USB 2 (a USB 2-only adapter, a plug not fully in) still works, but only offers 1080p at 50 fps or less, so Suzul
// drops to 720p; this is what lets the sidebar say so instead of leaving it looking like a resolution bug.
import Foundation
import IOKit

struct UsbLink: Hashable {
    /// Bits a second the link runs at: 480_000_000 for USB 2, 5_000_000_000 or more for USB 3.
    let speed: Int64
    /// Hubs between the card and the Mac, nearest the card first. Empty when it is plugged into the Mac itself.
    let hubs: [String]

    /// Below USB 3: too slow for uncompressed 1080p at 60 fps.
    var isSlow: Bool { speed < 5_000_000_000 }

    /// e.g. "USB 3 at 5 Gb/s, through USB3.1 Hub" or "USB 2 at 480 Mb/s, plugged into the Mac".
    var summary: String {
        let generation = speed >= 5_000_000_000 ? "USB 3" : speed >= 480_000_000 ? "USB 2" : "USB 1"
        let rate = speed >= 1_000_000_000 ? "\(speed / 1_000_000_000) Gb/s" : "\(speed / 1_000_000) Mb/s"
        let place = hubs.isEmpty ? "plugged into the Mac" : "through " + hubs.joined(separator: ", then ")
        return "\(generation) at \(rate), \(place)"
    }

    static let slowWarning = "The card is connected at USB 2 speed, so it can only send 720p at 60 fps. Plug it into a USB 3 port or hub; USB-C adapters often carry only USB 2, or do so in one orientation."

    /// The USB location ID inside a UVC device's AVFoundation unique ID, which macOS builds as "0x" + location ID +
    /// 4 hex digits of vendor ID + 4 of product ID (e.g. "0x210000345f2131": location 0x00210000, 345f:2131).
    /// Nil for anything else (virtual cameras use a UUID). An undocumented format: if macOS changes it, the lookup
    /// just finds nothing and no speed is shown.
    static func locationID(fromUniqueID id: String) -> UInt32? {
        guard id.hasPrefix("0x"), id.count > 10 else { return nil }
        let hex = id.dropFirst(2).dropLast(8)
        guard !hex.isEmpty, hex.count <= 8 else { return nil }
        return UInt32(hex, radix: 16)
    }

    /// Looks the device up in the I/O Registry. Nil when it is not a USB device or cannot be found.
    static func of(uniqueID: String) -> UsbLink? {
        guard let loc = locationID(fromUniqueID: uniqueID), let match = IOServiceMatching("IOUSBHostDevice") else { return nil }
        (match as NSMutableDictionary)["IOPropertyMatch"] = ["locationID": NSNumber(value: loc)]
        let dev = IOServiceGetMatchingService(kIOMainPortDefault, match)
        guard dev != 0 else { return nil }
        defer { IOObjectRelease(dev) }
        guard let speed = (prop(dev, "UsbLinkSpeed") as? NSNumber)?.int64Value else { return nil }
        // Walk up the USB plane: every parent that is itself a USB device is a hub; the controller ends it.
        var hubs: [String] = []
        var entry = dev
        IOObjectRetain(entry)
        while true {
            var parent: io_registry_entry_t = 0
            let ok = IORegistryEntryGetParentEntry(entry, kIOUSBPlane, &parent) == KERN_SUCCESS
            IOObjectRelease(entry)
            guard ok else { break }
            entry = parent
            guard IOObjectConformsTo(entry, "IOUSBHostDevice") != 0 else { IOObjectRelease(entry); break }
            hubs.append(prop(entry, "USB Product Name") as? String ?? "a USB hub")
        }
        return UsbLink(speed: speed, hubs: hubs)
    }

    private static let kIOUSBPlane = "IOUSB"
    private static func prop(_ e: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(e, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
