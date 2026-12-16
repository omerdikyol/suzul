import CoreAudio
import Foundation

/// The volume, remembered per output device: 15% is right for earbuds and close to silent on laptop speakers, and
/// with one shared level a bluetooth connect or disconnect sounded like the sound had gone.
struct OutputVolume {
    static let key = "volumeByOutput"
    let defaults: UserDefaults
    var device: String?     // UID of the default output device; nil if there is none

    var level: Double {
        get {
            let saved = defaults.dictionary(forKey: Self.key) as? [String: Double] ?? [:]
            // Before anything is saved per device, the old shared level stands. After that, a new device starts at full.
            if saved.isEmpty || device == nil { return defaults.double(forKey: "volume") }
            return saved[device!] ?? 1
        }
        nonmutating set {
            defaults.set(newValue, forKey: "volume")
            guard let device else { return }
            var saved = defaults.dictionary(forKey: Self.key) ?? [:]
            saved[device] = newValue; defaults.set(saved, forKey: Self.key)
        }
    }

    /// Gives a device the current level if nothing is saved yet, so the old shared level goes to the first one seen.
    func adopt() { if defaults.dictionary(forKey: Self.key) == nil, device != nil { level = level } }

    private static var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    static func defaultDevice() -> String? {
        var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }

    /// Calls `changed` on the main queue whenever the default output device changes, for the life of the app.
    static func watch(_ changed: @escaping () -> Void) {
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { _, _ in changed() }
    }
}
