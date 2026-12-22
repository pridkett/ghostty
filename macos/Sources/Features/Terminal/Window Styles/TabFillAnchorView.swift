import AppKit

/// Colors the tab that it's placed in.
///
/// AppKit has no API for a tab's background. This is meant to go in the
/// `accessoryView` of a window's tab, which AppKit puts inside the tab's
/// button in the tab bar. That tells us which button belongs to the window,
/// however tabs are moved around, and we add our fill to that button.
final class TabFillAnchorView: NSView {
    /// The color of the tab, or nil to leave it alone.
    var color: NSColor? {
        didSet { syncFill() }
    }

    /// Called after the tab bar moved to another window. A tab group has a
    /// single tab bar, which is always in the window of the selected tab, so
    /// this happens whenever another tab is selected.
    var onTabBarMoved: (() -> Void)?

    private let fillView = TabFillView()

    override var intrinsicContentSize: NSSize { .zero }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncFill()

        // The tab group only knows its new selected window after the move.
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.onTabBarMoved?() }
    }

    override func layout() {
        super.layout()
        syncFill()
    }

    private func syncFill() {
        guard let color, window != nil,
              let tabButton = firstSuperview(withClassName: "NSTabButton") else {
            removeFill()
            return
        }

        // Since macOS 26 a tab is made of glass, which would cover the fill, so we
        // put it at the back of what's on the glass.
        let container = tabButton.firstDescendant(withID: "_tabButtonContainerView") ?? tabButton

        // AppKit picks the colors of the title and the close button. This makes it
        // pick ones that are readable on the fill.
        let appearance: NSAppearance.Name = color.isLightColor ? .aqua : .darkAqua
        if container.appearance?.name != appearance {
            container.appearance = NSAppearance(named: appearance)
        }

        fillView.color = color
        guard fillView.superview !== container else { return }
        removeFill()
        fillView.frame = container.bounds
        fillView.autoresizingMask = [.width, .height]
        container.addSubview(fillView, positioned: .below, relativeTo: nil)
    }

    private func removeFill() {
        fillView.superview?.appearance = nil
        fillView.removeFromSuperview()
    }
}

/// The colored background of a tab.
private final class TabFillView: NSView {
    var color: NSColor = .clear {
        didSet { needsDisplay = true }
    }

    override var allowsVibrancy: Bool { false }

    /// Leave the mouse to the tab.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()

        // Tabs are capsules since macOS 26 and rectangles before that.
        if #available(macOS 26.0, *) {
            let radius = bounds.height / 2
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        } else {
            bounds.fill()
        }
    }
}
