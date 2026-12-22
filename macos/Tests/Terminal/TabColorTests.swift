import AppKit
import Testing
@testable import Ghostty

/// Has the name of AppKit's private class, which the anchor looks for.
private final class NSTabButton: NSView {}

@MainActor
struct TabColorTests {
    private let light = NSColor(srgbRed: 0.53, green: 0.69, blue: 0.84, alpha: 1)
    private let dark = NSColor(srgbRed: 0, green: 0.2, blue: 0.1, alpha: 1)

    private func window() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    @Test func fillFollowsColor() {
        let window = window()
        let button = NSTabButton()
        let anchor = TabFillAnchorView()
        button.addSubview(anchor)
        window.contentView?.addSubview(button)
        #expect(button.subviews == [anchor])

        anchor.color = light
        #expect(button.subviews.count == 2)
        #expect(button.subviews.last === anchor)
        #expect(button.appearance?.name == .aqua)

        anchor.color = dark
        #expect(button.subviews.count == 2)
        #expect(button.appearance?.name == .darkAqua)

        anchor.color = nil
        #expect(button.subviews == [anchor])
        #expect(button.appearance == nil)
    }

    @Test func fillMovesWithAnchor() {
        let window = window()
        let first = NSTabButton()
        let second = NSTabButton()
        window.contentView?.addSubview(first)
        window.contentView?.addSubview(second)
        let anchor = TabFillAnchorView()
        anchor.color = light
        first.addSubview(anchor)
        #expect(first.subviews.count == 2)

        anchor.removeFromSuperview()
        #expect(first.subviews.isEmpty)
        #expect(first.appearance == nil)

        second.addSubview(anchor)
        #expect(second.subviews.count == 2)
    }

    @Test func userColorWinsOverProgramColor() {
        let window = TerminalWindow(
            contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        #expect(window.effectiveTabColor == nil)

        window.programTabColor = light
        #expect(window.effectiveTabColor == light)

        window.tabColor = .red
        #expect(window.effectiveTabColor == .systemRed)
        window.programTabColor = dark
        #expect(window.effectiveTabColor == .systemRed)

        window.tabColor = .none
        #expect(window.effectiveTabColor == dark)
    }
}
