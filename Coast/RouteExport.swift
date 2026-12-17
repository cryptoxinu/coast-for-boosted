import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// GPX 1.1 track, created only when the rider taps Export GPX.
struct GPXFile: Transferable {
    static let contentType = UTType(filenameExtension: "gpx", conformingTo: .xml) ?? .xml
    let route: RideRoute
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: contentType) { file in
            Data(GPX.document(file.route, name: file.name).utf8)
        }
        .suggestedFileName { $0.name + ".gpx" }
    }
}

enum GPX {
    static func document(_ route: RideRoute, name: String) -> String {
        let time = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        var lines = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<gpx version="1.1" creator="Coast" xmlns="http://www.topografix.com/GPX/1/1">"#,
            "<metadata><name>\(escape(name))</name><time>\(route.start.formatted(time))</time></metadata>",
            "<trk><name>\(escape(name))</name><type>skateboard</type><trkseg>",
        ]
        for point in route.points {
            var line = String(format: #"<trkpt lat="%.7f" lon="%.7f">"#, point.latitude, point.longitude)
            if let altitude = point.altitude { line += String(format: "<ele>%.1f</ele>", altitude) }
            line += "<time>\(point.time.formatted(time))</time></trkpt>"
            lines.append(line)
        }
        lines.append("</trkseg></trk></gpx>")
        return lines.joined(separator: "\n")
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
