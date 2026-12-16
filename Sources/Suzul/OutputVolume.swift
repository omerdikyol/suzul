import CoreAudio
import Foundation

/// The volume, remembered per output device: 15% is right for earbuds and close to silent on laptop speakers, and
/// with one shared level a bluetooth connect or disconnect sounded like the sound had gone.
/// Known limit: keyed on the system's default output, which is where AVAudioEngine goes for bluetooth but not always
/// (it stayed on the speakers when an aggregate device was the default). If that bites, key on
/// `engine.outputNode.auAudioUnit.deviceID`, reported from DelayedAudio's configuration-change handler.
struct OutputVolume {
    static let key = "volumeByOutput"
    let defaults: UserDefaults
    var device: String?     // UID of the default output device; nil if there is none

    var level: Double {
        get {
            let saved = defaults.dictionary(forKey: Self.key) as? [String: Double] ?? [:]
            // A device with nothing saved takes the level last set anywhere: jumping to full in headphones would hurt.
            return device.flatMap { saved[$0] } ?? defaults.double(forKey: "volume")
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
