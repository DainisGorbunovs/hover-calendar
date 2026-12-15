import SwiftUI

struct GlobePlaceLabels: View {
    let camera: GlobeCamera
    let pins: [(String, CGPoint)]
    let selectedName: String?
    var topLeadingWidth: CGFloat = 80
    var gaugePins: [(String, CGPoint)] = []

    private struct Place: Decodable { let name: String; let lat: Double; let lon: Double }
    private static let places: [Place] = {
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        guard let url = bundle.url(forResource: "GlobePlaces", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Place].self, from: data)) ?? []
    }()

    /// Find the closest known city name within `maxKm` of `(latitude, longitude)` for live hover readouts.
    static func nearestName(latitude: Double, longitude: Double, maxKm: Double) -> String? {
        let rad = Double.pi / 180.0
        let cosLat = cos(latitude * rad)
        var best: (name: String, km: Double)?

        func check(name: String, lat: Double, lon: Double) {
            let dLat = (lat - latitude) * 111.32
            var dLonDeg = lon - longitude
            if dLonDeg > 180 { dLonDeg -= 360 } else if dLonDeg < -180 { dLonDeg += 360 }
            let dLon = dLonDeg * 111.32 * cosLat
            let km = hypot(dLat, dLon)
            if km <= maxKm, km < (best?.km ?? .infinity) {
                best = (name, km)
            }
        }

        for loc in WorldClockLocation.locations {
            check(name: loc.name, lat: loc.latitude, lon: loc.longitude)
        }
        for place in places {
            check(name: place.name, lat: place.lat, lon: place.lon)
        }
        return best?.name
    }

    var body: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size).insetBy(dx: 4, dy: 3)
            var occupied = [CGRect(x: 0, y: 0, width: topLeadingWidth, height: 26),
                            CGRect(x: size.width - 30, y: 0, width: 30, height: 26),
                            CGRect(x: 0, y: size.height - 38, width: size.width, height: 38)]
            let gaugeNames = Set(gaugePins.map(\.0))
            for (_, pt) in gaugePins {
                occupied.append(CGRect(x: pt.x - 18, y: pt.y - 36, width: 36, height: 50))
            }
            func label(_ name: String, at point: CGPoint, drawDot: Bool) {
                let text = context.resolve(Text(name).font(.system(size: 9, weight: .semibold)).foregroundColor(.white))
                let extent = text.measure(in: size)
                for top in [point.y - extent.height - 5, point.y + 5] {
                    let rect = CGRect(x: point.x - extent.width / 2, y: top, width: extent.width, height: extent.height)
                    guard bounds.contains(rect), !occupied.contains(where: { $0.intersects(rect) }) else { continue }
                    var halo = context
                    halo.addFilter(.shadow(color: .black.opacity(0.95), radius: 2.0))
                    halo.draw(text, in: rect)
                    var ink = context
                    ink.addFilter(.shadow(color: .black.opacity(0.9), radius: 0.7))
                    ink.draw(text, in: rect)
                    if drawDot {
                        ink.fill(Path(ellipseIn: CGRect(x: point.x - 1.6, y: point.y - 1.6, width: 3.2, height: 3.2)), with: .color(.white))
                    }
                    occupied.append(rect.insetBy(dx: -5, dy: -4))
                    return
                }
            }
            for (name, point) in pins where name == selectedName && !gaugeNames.contains(name) {
                label(name, at: point, drawDot: false)
            }
            for (name, point) in pins where name != selectedName && !gaugeNames.contains(name) {
                label(name, at: point, drawDot: false)
            }
            if camera.zoom >= 1.2 {
                let limit = camera.zoom >= 3.5 ? 16 : 12
                for place in Self.places where !pins.contains(where: { $0.0 == place.name }) && !gaugeNames.contains(place.name) {
                    if let point = camera.project(latitude: place.lat, longitude: place.lon, in: size) {
                        label(place.name, at: point, drawDot: true)
                        if occupied.count >= limit { break }
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }
}
