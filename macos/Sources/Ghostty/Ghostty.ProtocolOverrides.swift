import Foundation
import GhosttyKit

extension Ghostty {
    /// Terminal protocols that were switched on or off from the menu. These are applied on
    /// top of the config files and command line, and are remembered across launches. A nil
    /// value has never been changed from the menu, so it follows the configuration.
    struct ProtocolOverrides: Equatable {
        private static let kittyGraphicsKey = "ProtocolKittyGraphics"
        private static let terminalAudioKey = "ProtocolTerminalAudio"
        private static let ansiMusicKey = "ProtocolANSIMusic"

        /// The `image-storage-limit` used to enable graphics when the configuration
        /// disables them. This matches the default of that option.
        static let defaultImageStorageLimit: UInt32 = 320_000_000

        var kittyGraphics: Bool?
        var terminalAudio: Bool?
        var ansiMusic: Bool?

        init(kittyGraphics: Bool? = nil, terminalAudio: Bool? = nil, ansiMusic: Bool? = nil) {
            self.kittyGraphics = kittyGraphics
            self.terminalAudio = terminalAudio
            self.ansiMusic = ansiMusic
        }

        init(from defaults: UserDefaults) {
            kittyGraphics = defaults.object(forKey: Self.kittyGraphicsKey) as? Bool
            terminalAudio = defaults.object(forKey: Self.terminalAudioKey) as? Bool
            ansiMusic = defaults.object(forKey: Self.ansiMusicKey) as? Bool
        }

        func save(to defaults: UserDefaults) {
            defaults.set(kittyGraphics, forKey: Self.kittyGraphicsKey)
            defaults.set(terminalAudio, forKey: Self.terminalAudioKey)
            defaults.set(ansiMusic, forKey: Self.ansiMusicKey)
        }

        /// Apply the overrides to a configuration that is loaded but not yet finalized.
        func apply(to config: ghostty_config_t) {
            var lines: [String] = []

            if let kittyGraphics {
                if !kittyGraphics {
                    lines.append("image-storage-limit = 0")
                } else if Config.imageStorageLimit(of: config) == 0 {
                    // Only replace a zero so that we keep a custom limit.
                    lines.append("image-storage-limit = \(Self.defaultImageStorageLimit)")
                }
            }

            if let terminalAudio {
                lines.append("audio-protocol = \(terminalAudio)")
            }

            if let ansiMusic {
                lines.append("ansi-music = \(ansiMusic)")
            }

            guard !lines.isEmpty else { return }
            let str = lines.joined(separator: "\n") + "\n"
            ghostty_config_load_string(config, str, UInt(str.utf8.count))
        }
    }
}
