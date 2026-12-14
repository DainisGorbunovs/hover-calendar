import MapKit

struct WeatherTileID: Hashable {
    let x: Int
    let y: Int
    let zoom: Int

    var width: Double { MKMapRect.world.width / Double(1 << zoom) }
    var rect: MKMapRect { MKMapRect(x: Double(x) * width, y: Double(y) * width, width: width, height: width) }

    init(x: Int, y: Int, zoom: Int) {
        self.x = x
        self.y = y
        self.zoom = zoom
    }

    init(at point: MKMapPoint, zoom: Int) {
        let count = 1 << zoom
        let width = MKMapRect.world.width / Double(count)
        let column = Int(floor(point.x / width))
        self.init(x: ((column % count) + count) % count,
                  y: min(count - 1, max(0, Int(floor(point.y / width)))), zoom: zoom)
    }

    func overlaps(_ other: Self) -> Bool {
        // Slippy-map cells are either disjoint or one contains the other.
        let (fine, coarse) = zoom >= other.zoom ? (self, other) : (other, self)
        let shift = fine.zoom - coarse.zoom
        return fine.x >> shift == coarse.x && fine.y >> shift == coarse.y
    }
}

/// Snapping outwards to map cells gives the renderer some room to pan and
/// keeps tiny camera changes from starting another SQLite read.
struct WeatherMapViewport: Hashable {
    let cells: [WeatherTileID]

    init(rect: MKMapRect) {
        let world = MKMapRect.world.width
        let span = max(1, max(rect.width, rect.height))
        let zoom = min(16, max(0, Int(ceil(log2(world / span)))))
        let count = 1 << zoom
        let width = world / Double(count)
        let top = min(count - 1, max(0, Int(floor(rect.minY / width))))
        let bottom = min(count - 1, max(top, Int(ceil(rect.maxY / width)) - 1))
        let start = Int(floor(rect.minX / width))
        let columns = min(count, max(1, Int(ceil(rect.maxX / width)) - start))
        cells = (top...bottom).flatMap { y in
            (start..<(start + columns)).map { x in
                WeatherTileID(x: ((x % count) + count) % count, y: y, zoom: zoom)
            }
        }
    }

    init(around city: WorldClockLocation) {
        let point = MKMapPoint(CLLocationCoordinate2D(latitude: city.latitude, longitude: city.longitude))
        let extent = 720_000 * MKMapPointsPerMeterAtLatitude(min(85, abs(city.latitude)))
        self.init(rect: MKMapRect(x: point.x - extent / 2, y: point.y - extent / 2, width: extent, height: extent))
    }
}
