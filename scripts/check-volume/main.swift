// Self-check for OutputVolume (volume per output device). Run:
//   swiftc Sources/Suzul/OutputVolume.swift scripts/check-volume/main.swift -o /tmp/check-volume && /tmp/check-volume
import Foundation
let suite = "suzul.check-volume", d = UserDefaults(suiteName: suite)!
d.removePersistentDomain(forName: suite)
defer { d.removePersistentDomain(forName: suite) }
d.set(0.15, forKey: "volume")
var v = OutputVolume(defaults: d, device: "earbuds")
v.adopt()
precondition(v.level == 0.15, "the old shared level goes to the first device")
v.device = "speakers"
precondition(v.level == 0.15, "a new device takes the level last set, not full")
v.level = 0.8
v.device = "earbuds"
precondition(v.level == 0.15, "changing the speakers leaves the earbuds alone")
v.device = "speakers"
precondition(v.level == 0.8, "and the speakers keep theirs")
v.device = nil
precondition(v.level == 0.8, "no output device: the last level set")
print("check-volume OK")
