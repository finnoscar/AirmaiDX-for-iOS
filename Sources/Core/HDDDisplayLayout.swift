import CoreGraphics

/// HDD's guest display is a portrait cabinet: the lower square contains the
/// circular playfield. Crop the viewport, never the guest render target.
public struct HDDDisplayLayout: Equatable, Sendable {
    public let viewport: CGRect
    public let frame: CGRect

    public init(bounds: CGRect, renderSize: CGSize, playfieldOnly: Bool) {
        guard bounds.width > 0, bounds.height > 0, renderSize.width > 0, renderSize.height > 0 else {
            viewport = .zero
            frame = .zero
            return
        }
        let visibleHeight = playfieldOnly ? min(renderSize.width, renderSize.height) : renderSize.height
        let scale = min(bounds.width / renderSize.width, bounds.height / visibleHeight)
        let width = renderSize.width * scale
        let height = renderSize.height * scale
        let visible = visibleHeight * scale
        viewport = CGRect(x: bounds.midX - width / 2, y: bounds.midY - visible / 2, width: width, height: visible)
        frame = CGRect(x: 0, y: visible - height, width: width, height: height)
    }
}

/// Use the enclosing window size, before the trailing controls take space.
/// Measuring the remaining viewport would make the controls repeatedly appear
/// and disappear when a resizable window is near the breakpoint.
public struct HDDGameWindowLayout: Equatable, Sendable {
    public let isWide: Bool
    public let usesSideControls: Bool
    public static let sideControlsWidth: CGFloat = 64

    public init(size: CGSize, isPad: Bool) {
        isWide = size.height > 0 && size.width > size.height
        usesSideControls = isPad && isWide && size.width >= 620 && size.height >= 360
            && size.width - Self.sideControlsWidth >= size.height
    }
}

public enum ExternalDisplayRotation: Int, Codable, CaseIterable, Sendable {
    case automatic = -1
    case upright = 0
    case clockwise = 1
    case upsideDown = 2
    case counterclockwise = 3
}

public struct HDDExternalDisplayLayout: Equatable, Sendable {
    public let size: CGSize
    public let quarterTurns: Int

    public init(output: CGSize, render: CGSize, rotation: ExternalDisplayRotation, fit: DisplayMode) {
        quarterTurns = rotation == .automatic ? (output.width > output.height && render.height > render.width ? 1 : 0)
            : rotation.rawValue
        guard output.width > 0, output.height > 0, render.width > 0, render.height > 0 else {
            size = .zero
            return
        }
        let available = quarterTurns.isMultiple(of: 2) ? output : CGSize(width: output.height, height: output.width)
        if fit == .stretch {
            size = available
        } else {
            let x = available.width / render.width
            let y = available.height / render.height
            let scale = fit == .fill ? max(x, y) : min(x, y)
            size = CGSize(width: render.width * scale, height: render.height * scale)
        }
    }
}
