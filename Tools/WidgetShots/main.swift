import SwiftUI
import WidgetKit

let now = Date.now
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let fresh = WidgetSnapshot.sample(at: now)

@MainActor func tile(_ entry: BoardEntry, _ family: WidgetFamily, _ width: CGFloat, _ height: CGFloat) -> some View {
    BoardWidgetView(entry: entry, family: family)
        .padding(16).frame(width: width, height: height)
        .background { WidgetBackdrop() }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
}

@MainActor func lock(_ entry: BoardEntry) -> some View {
    VStack(spacing: 10) {
        BoardWidgetView(entry: entry, family: .accessoryInline).font(.subheadline.weight(.medium))
        HStack(spacing: 20) {
            BoardWidgetView(entry: entry, family: .accessoryCircular).frame(width: 72, height: 72)
            BoardWidgetView(entry: entry, family: .accessoryRectangular).frame(width: 160, height: 72)
        }
    }.foregroundStyle(.white)
}

@MainActor func save(_ name: String, _ view: some View) {
    let renderer = ImageRenderer(content: view.padding(24).background(Color(white: 0.32)).environment(\.colorScheme, .dark))
    renderer.scale = 3
    guard let data = renderer.uiImage?.pngData() else { fatalError("No image for \(name)") }
    try! data.write(to: folder.appending(path: "Widgets16-\(name).png"))
    print(name)
}

func edited(_ change: (inout WidgetSnapshot) -> Void) -> WidgetSnapshot {
    var copy = fresh
    change(&copy)
    return copy
}
let charging = edited { $0.charging?.value = true; $0.battery?.value = 47 }
let low = edited { $0.battery?.value = 12; $0.range?.value = 0; $0.metric = true }
let ride = RideAttributes(start: now.addingTimeInterval(-754), unit: "mi", speedUnit: "mph", startBattery: 82)
let riding = RideAttributes.ContentState(speed: 14, distance: "2.31", battery: 64)
let saved = RideAttributes.ContentState(phase: .saved, distance: "3.40", battery: 34, end: now)

MainActor.assumeIsolated {
    save("small", HStack(spacing: 16) {
        tile(BoardEntry(date: now, snapshot: fresh), .systemSmall, 170, 170)
        tile(BoardEntry(date: now, snapshot: charging), .systemSmall, 170, 170)
        tile(BoardEntry(date: now, snapshot: low), .systemSmall, 170, 170)
        tile(BoardEntry(date: now.addingTimeInterval(9 * 3600), snapshot: fresh), .systemSmall, 170, 170)
        tile(BoardEntry(date: now, snapshot: WidgetSnapshot()), .systemSmall, 170, 170)
    })
    save("medium", VStack(spacing: 16) {
        tile(BoardEntry(date: now, snapshot: fresh), .systemMedium, 364, 170)
        tile(BoardEntry(date: now.addingTimeInterval(9 * 3600), snapshot: charging), .systemMedium, 329, 155)
        tile(BoardEntry(date: now, snapshot: WidgetSnapshot()), .systemMedium, 364, 170)
    })
    save("large", HStack(spacing: 16) {
        tile(BoardEntry(date: now, snapshot: fresh), .systemLarge, 364, 382)
        tile(BoardEntry(date: now, snapshot: WidgetSnapshot()), .systemLarge, 329, 345)
    })
    save("lock", VStack(spacing: 24) {
        lock(BoardEntry(date: now, snapshot: fresh))
        lock(BoardEntry(date: now, snapshot: charging))
        lock(BoardEntry(date: now.addingTimeInterval(9 * 3600), snapshot: fresh))
        lock(BoardEntry(date: now, snapshot: WidgetSnapshot()))
    })
    save("activity", VStack(spacing: 16) {
        ForEach(Array([(riding, false), (riding, true), (saved, false)].enumerated()), id: \.offset) { _, item in
            let (state, stale) = item
            RideBanner(ride: ride, state: state, stale: stale).padding(14).frame(width: 371)
                .background(Color.road, in: RoundedRectangle(cornerRadius: 24))
        }
        HStack(spacing: 110) {
            Image(systemName: "figure.skateboarding").foregroundStyle(Color.ember)
            CompactSpeed(ride: ride, state: riding, stale: false)
        }.padding(.horizontal, 12).frame(height: 37).background(.black, in: Capsule())
    })
}
