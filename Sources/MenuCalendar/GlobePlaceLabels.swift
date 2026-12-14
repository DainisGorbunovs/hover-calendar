import SwiftUI

struct GlobePlaceLabels: View {
    let camera: GlobeCamera
    let pins: [(String, CGPoint)]
    let selectedName: String?
    var topLeadingWidth: CGFloat = 80

    private struct Place: Decodable { let name: String; let lat: Double; let lon: Double }
    private static let places: [Place] = {
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        guard let url = bundle.url(forResource: "GlobePlaces", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Place].self, from: data)) ?? []
    }()

    var body: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size).insetBy(dx: 4, dy: 3)
            var occupied = [CGRect(x: 0, y: 0, width: topLeadingWidth, height: 28),
                            CGRect(x: size.width - 31, y: 0, width: 31, height: 28),
                            CGRect(x: 0, y: size.height - 45, width: 154, height: 45),
                            CGRect(x: size.width - 105, y: size.height - 48, width: 105, height: 48)]
            func label(_ name: String, at point: CGPoint, drawDot: Bool) {
                let text = context.resolve(Text(name).font(.system(size: 9, weight: .semibold)).foregroundColor(.white))
                let extent = text.measure(in: size)
                for top in [point.y - extent.height - 5, point.y + 5] {
                    let rect = CGRect(x: point.x - extent.width / 2, y: top, width: extent.width, height: extent.height)
                    guard bounds.contains(rect), !occupied.contains(where: { $0.intersects(rect) }) else { continue }
                    var ink = context
                    ink.addFilter(.shadow(color: .black, radius: 1.2))
                    ink.draw(text, in: rect)
                    if drawDot { ink.fill(Path(ellipseIn: CGRect(x: point.x - 1.4, y: point.y - 1.4, width: 2.8, height: 2.8)), with: .color(.white)) }
                    occupied.append(rect.insetBy(dx: -5, dy: -4))
                    return
                }
            }
            for (name, point) in pins where name == selectedName { label(name, at: point, drawDot: false) }
            for (name, point) in pins where name != selectedName { label(name, at: point, drawDot: false) }
            if camera.zoom >= 2 {
                for place in Self.places where !pins.contains(where: { $0.0 == place.name }) {
                    if let point = camera.project(latitude: place.lat, longitude: place.lon, in: size) {
                        label(place.name, at: point, drawDot: true)
                        if occupied.count >= 11 { break }
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }
}
