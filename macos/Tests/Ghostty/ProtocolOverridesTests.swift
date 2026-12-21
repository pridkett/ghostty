import Foundation
import Testing
@testable import Ghostty

struct ProtocolOverridesTests {
    /// Load a config file with the given text and overrides.
    private func load(_ text: String, _ overrides: Ghostty.ProtocolOverrides) throws -> Ghostty.Config {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("ghostty")
        try text.write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        return Ghostty.Config(at: file.path(), overrides: overrides)
    }

    private func limit(_ config: Ghostty.Config) throws -> UInt32 {
        Ghostty.Config.imageStorageLimit(of: try #require(config.config))
    }

    @Test func noOverridesFollowsConfig() throws {
        let defaults = try load("", .init())
        #expect(defaults.kittyGraphics)
        #expect(defaults.terminalAudio)
        #expect(defaults.ansiMusic)

        let off = try load("image-storage-limit = 0\naudio-protocol = false\nansi-music = false", .init())
        #expect(!off.kittyGraphics)
        #expect(!off.terminalAudio)
        #expect(!off.ansiMusic)
    }

    @Test func ansiMusicOverrideWinsOverConfig() throws {
        #expect(!(try load("ansi-music = true", .init(ansiMusic: false))).ansiMusic)
        #expect(try load("ansi-music = false", .init(ansiMusic: true)).ansiMusic)
    }

    @Test func overridesWinOverConfig() throws {
        let off = try load(
            "image-storage-limit = 123\naudio-protocol = true",
            .init(kittyGraphics: false, terminalAudio: false))
        #expect(!off.kittyGraphics)
        #expect(!off.terminalAudio)
        #expect(off.errors.isEmpty)

        let on = try load(
            "image-storage-limit = 0\naudio-protocol = false",
            .init(kittyGraphics: true, terminalAudio: true))
        #expect(try limit(on) == Ghostty.ProtocolOverrides.defaultImageStorageLimit)
        #expect(on.terminalAudio)
    }

    @Test func enablingGraphicsKeepsCustomLimit() throws {
        let config = try load("image-storage-limit = 123", .init(kittyGraphics: true))
        #expect(try limit(config) == 123)
    }

    @Test func savesAndRestores() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(Ghostty.ProtocolOverrides(from: defaults) == .init())
        let overrides = Ghostty.ProtocolOverrides(kittyGraphics: false)
        overrides.save(to: defaults)
        #expect(Ghostty.ProtocolOverrides(from: defaults) == overrides)
    }
}
