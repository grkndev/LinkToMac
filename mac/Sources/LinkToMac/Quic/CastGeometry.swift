import CoreGraphics

/// Where the window with the phone's screen goes (QUIC plan, stage 3.6). Pure. The window is remembered by its long side and its middle, so turning the
/// phone gives a picture of the same size in the same place, and turning it back gives the same window again.
enum CastGeometry {
    struct Place: Equatable {
        var longSide: CGFloat
        var middle: CGPoint
    }

    /// The first time: four fifths of the screen's height, in its middle.
    static func first(visible: CGRect) -> Place {
        Place(longSide: (visible.height * 0.8).rounded(), middle: CGPoint(x: visible.midX, y: visible.midY))
    }

    /// The window for a picture of `picture` pixels: its shape exactly, wholly on the screen, never so small that its bar does not fit.
    static func frame(_ place: Place, picture: CGSize, visible: CGRect) -> CGRect {
        guard picture.width > 0, picture.height > 0, visible.width > 0, visible.height > 0 else { return visible }
        let long = max(picture.width, picture.height)
        var size = CGSize(width: place.longSide * picture.width / long, height: place.longSide * picture.height / long)
        let least = minimum(picture: picture)
        if size.width < least.width { size = least }
        let share = min(1, visible.width / size.width, visible.height / size.height)
        size = CGSize(width: (size.width * share).rounded(), height: (size.height * share).rounded())
        let x = min(max(place.middle.x - size.width / 2, visible.minX), visible.maxX - size.width)
        let y = min(max(place.middle.y - size.height / 2, visible.minY), visible.maxY - size.height)
        // To the even side: always rounding a half up would move the window a little with every turn of the phone.
        return CGRect(x: x.rounded(.toNearestOrEven), y: y.rounded(.toNearestOrEven), width: size.width, height: size.height)
    }

    /// Room for the traffic lights, a name and two buttons.
    static func minimum(picture: CGSize) -> CGSize {
        let width: CGFloat = 220
        return CGSize(width: width, height: (width * picture.height / max(picture.width, 1)).rounded())
    }

    /// What is remembered of a window the user moved or resized.
    static func place(of frame: CGRect) -> Place {
        Place(longSide: max(frame.width, frame.height), middle: CGPoint(x: frame.midX, y: frame.midY))
    }
}
