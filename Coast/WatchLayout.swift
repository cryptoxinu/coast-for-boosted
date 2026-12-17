import CoreGraphics

/// Where the Watch speed face goes on the whole display. The gauge is as large as the display
/// allows and as high as the clock in the top-right corner allows, rather than centred in the
/// area below the clock, which left the face sitting low on every size.
///
/// Sizes in points: 40 mm 162×197, 41 mm 176×215, 42 mm (Series 10+) 187×223,
/// 44 mm 184×224, 45 mm 198×242, 46 mm 208×248, 49 mm Ultra and Ultra 2 205×251,
/// Ultra 3 and later 211×257.
struct WatchFaceLayout: Equatable {
    /// Gap between the gauge and the display edge.
    static let margin: CGFloat = 2
    /// Gap between the gauge and the clock.
    static let clockGap: CGFloat = 3
    /// The clock's band, as shares of the display: the time sits in the top-right corner and
    /// ends about 11% (40 mm) to 14% (49 mm) of the way down, and starts about 75% across.
    /// These allow for wider times like 12:45.
    static let clockShare: CGFloat = 0.30
    static let clockHeight: CGFloat = 0.15
    /// The battery and detail line sits this far below the gauge's centre, in diameters.
    static let footerOffset: CGFloat = 0.4
    /// Half the footer line's height, in diameters.
    static let footerHalfHeight: CGFloat = 0.05
    /// Space kept under the footer for the display's rounded corners.
    static let bottomMargin: CGFloat = 6

    let diameter: CGFloat
    let center: CGPoint

    var footerY: CGFloat { center.y + diameter * Self.footerOffset }
    var footerWidth: CGFloat { diameter * 0.74 }

    /// `display` is the full screen, safe area included.
    init(display: CGSize) {
        let width = display.width, height = display.height
        let top = height * Self.clockHeight
        let largest = max(40, min(width, height) - 2 * Self.margin)
        // Distance from the centre line to the clock's left edge.
        let clockX = width * (1 - Self.clockShare) - width / 2
        var size = largest
        var y = height / 2
        while size > 40 {
            let radius = size / 2
            let reach = radius + Self.clockGap
            let belowClock = reach > clockX ? top + (reach * reach - clockX * clockX).squareRoot() : 0
            y = max(belowClock, radius + Self.margin)
            if y + size * (Self.footerOffset + Self.footerHalfHeight) <= height - Self.bottomMargin { break }
            size -= 1
        }
        diameter = size
        center = CGPoint(x: width / 2, y: y)
    }

    /// The clock's band, as the layout assumes it.
    static func clock(display: CGSize) -> CGRect {
        CGRect(x: display.width * (1 - clockShare), y: 0, width: display.width * clockShare,
               height: display.height * clockHeight)
    }

    /// Whether the gauge's outer edge stays clear of `rect`.
    func clears(_ rect: CGRect) -> Bool {
        let nearest = CGPoint(x: min(max(center.x, rect.minX), rect.maxX), y: min(max(center.y, rect.minY), rect.maxY))
        let dx = nearest.x - center.x, dy = nearest.y - center.y
        return (dx * dx + dy * dy).squareRoot() >= diameter / 2
    }
}
