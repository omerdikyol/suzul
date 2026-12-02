// Checks reading the USB location out of AVFoundation device IDs, then prints the link of every attached capture
// device. Run: swiftc Sources/Suzul/UsbLink.swift scripts/check-usb/main.swift -o /tmp/check-usb && /tmp/check-usb
import AVFoundation

assert(UsbLink.locationID(fromUniqueID: "0x210000345f2131") == 0x0021_0000)    // card behind a hub
assert(UsbLink.locationID(fromUniqueID: "0x1100000345f2131") == 0x0110_0000)   // card on a Mac port
assert(UsbLink.locationID(fromUniqueID: "0x0345f2131") == 0)
assert(UsbLink.locationID(fromUniqueID: "7626645E-4425-469E-9D8B-97E0FA59AC75") == nil)   // virtual camera
assert(UsbLink.locationID(fromUniqueID: "0x345f2131") == nil)
assert(UsbLink(speed: 480_000_000, hubs: []).summary == "USB 2 at 480 Mb/s, plugged into the Mac")
assert(UsbLink(speed: 5_000_000_000, hubs: ["USB3.1 Hub"]).summary == "USB 3 at 5 Gb/s, through USB3.1 Hub")
assert(UsbLink(speed: 480_000_000, hubs: []).isSlow && !UsbLink(speed: 10_000_000_000, hubs: []).isSlow)
print("parsing: ok")
for d in AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices {
    print("\(d.localizedName): \(UsbLink.of(uniqueID: d.uniqueID)?.summary ?? "not a USB device")")
}
