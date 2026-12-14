import CoreImage
import MapKit
import MetalKit
import SQLite3

/// The three map products Weather has actually displayed. Frame times belong
/// to the tile product; the filesystem modification time isn't a forecast time.
struct WeatherMapFrame {
    let patches: [WeatherMapPatch]
    let reading: String?
    let source: String
    let date: Date
    var radar = false
    var hasCoverageGaps = true
}

enum WeatherMapCache {
    static let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
        "Library/Containers/com.apple.weather/Data/Library/Caches/MapOverlays", isDirectory: true)

    private struct Tile {
        let id: Int64
        let cell: WeatherTileID
        let date: Date
    }

    static func frame(layer: GlobeLayer, city: WorldClockLocation, at now: Date,
                      viewport: WeatherMapViewport? = nil, directory: URL = directory) -> WeatherMapFrame? {
        let area = viewport ?? WeatherMapViewport(around: city)
        return withTiles(layer: layer, city: city, at: now, area: area, directory: directory) { date, cells, point, sample in
            let radar = layer == .precipitation
            let stops = radar ? WeatherColorScale.precipitationRadar : layer.colorStops!
            func value(_ p: Double) -> Double { radar ? 5 + 50 * p : layer.value(at: p) }
            let citySample = sample(point)
            var patches = [WeatherMapPatch]()
            for cell in area.cells {
                guard !Task.isCancelled else { return nil }
                guard cells.contains(where: cell.overlaps) else { continue }
                let rect = cell.rect
                let patch = WeatherMapPatch(rect: rect, side: layer == .temperature ? 512 : 256, stops: stops, layer: layer,
                                            value: value) { u, v in
                    sample(MKMapPoint(x: rect.minX + u * rect.width, y: rect.minY + v * rect.height))
                }
                if let patch { patches.append(patch) }
            }
            if !patches.isEmpty || citySample != nil {
                let reading = reading(layer: layer, sample: citySample)
                let gaps = patches.count != area.cells.count || patches.contains { $0.coverageMask != nil }
                let frame = WeatherMapFrame(patches: patches, reading: reading, source: radar ? "Radar" : "Map tiles",
                                            date: date, radar: radar, hasCoverageGaps: gaps)
                return (frame, !patches.isEmpty)
            }
            return nil
        }
    }

    /// Sample directly from the original bytes into the globe's geographic
    /// texture. This path has no PNG encoding or intermediate MapKit patches.
    static func globe(layer: GlobeLayer, city: WorldClockLocation, region: WeatherRegion, at now: Date,
                      directory: URL = directory) -> GlobeTileField? {
        let world = MKMapRect.world.width
        let north = MKMapPoint(CLLocationCoordinate2D(latitude: min(85, region.north), longitude: 0)).y
        let south = MKMapPoint(CLLocationCoordinate2D(latitude: max(-85, region.north - region.latitudeSpan), longitude: 0)).y
        let rect = MKMapRect(x: (region.west + 180) / 360 * world, y: north,
                             width: region.longitudeSpan / 360 * world, height: south - north)
        return withTiles(layer: layer, city: city, at: now, area: WeatherMapViewport(rect: rect),
                         directory: directory) { date, _, cityPoint, sample in
            let side = 192
            var pixels = [SIMD2<UInt16>](repeating: .zero, count: side * side)
            var vectors = layer == .wind ? [SIMD2<Float>](repeating: .zero, count: side * side) : []
            var count = 0
            for row in 0..<side {
                guard !Task.isCancelled else { return nil }
                let lat = region.north - Double(row) / Double(side - 1) * region.latitudeSpan
                guard abs(lat) <= 85.05113 else { continue }
                let y = MKMapPoint(CLLocationCoordinate2D(latitude: lat, longitude: 0)).y
                for column in 0..<side {
                    let x = rect.minX + Double(column) / Double(side - 1) * rect.width
                    guard let pixel = sample(MKMapPoint(x: x, y: y)) else { continue }
                    let index = row * side + column
                    pixels[index] = SIMD2(UInt16((min(1, max(0, pixel.position)) * 65535).rounded()), 65535)
                    if !vectors.isEmpty { vectors[index] = pixel.wind }
                    count += 1
                }
            }
            guard count > 0 else { return nil }
            let field = GlobeTileField(source: .cache, layer: layer, region: region, date: date,
                                       width: side, height: side,
                                       pixels: pixels, vectors: vectors,
                                       reading: reading(layer: layer, sample: sample(cityPoint)),
                                       radar: layer == .precipitation)
            return (field, true)
        }
    }

    private static func physicalValue(for layer: GlobeLayer, position: Double) -> Double {
        layer == .precipitation ? 5 + 50 * position : layer.value(at: position)
    }

    private static func reading(layer: GlobeLayer, sample citySample: WeatherMapPatch.Pixel?) -> String? {
        return citySample.map { sample -> String in
            switch layer {
            case .temperature: return "\(Int(physicalValue(for: layer, position: sample.position).rounded()))°C"
            case .wind: return "\(Int((physicalValue(for: layer, position: sample.position) / 1.609344).rounded())) mph"
            case .precipitation: return sample.position <= 0 ? "No echo" : "\(Int(physicalValue(for: layer, position: sample.position).rounded())) dBZ"
            case .daylight: return ""
            }
        }
    }

    private static func withTiles<Result>(
        layer: GlobeLayer, city: WorldClockLocation, at now: Date, area: WeatherMapViewport, directory: URL,
        render: (Date, [WeatherTileID], MKMapPoint, (MKMapPoint) -> WeatherMapPatch.Pixel?) -> (Result, Bool)?
    ) -> Result? {
        let product: String
        let tolerance: TimeInterval
        switch layer {
        case .temperature: (product, tolerance) = ("temperature", 3600)
        case .wind: (product, tolerance) = ("wind", 1800)
        case .precipitation: (product, tolerance) = ("precipitationRadarMap", 600)
        case .daylight: return nil
        }
        var db: OpaquePointer?
        let path = directory.appendingPathComponent("Cache.db").path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        let point = MKMapPoint(CLLocationCoordinate2D(latitude: city.latitude, longitude: city.longitude))
        // CFURLCache reuses the row for a URL on refresh. Its time_stamp can
        // predate today's body by days. Temperature has no frameTime in its URL.
        let metadata = layer == .temperature ? ", b.response_object" : ""
        let join = layer == .temperature ? "LEFT JOIN cfurl_cache_blob_data b USING(entry_ID)" : ""
        let query = """
            SELECT entry_ID, request_key, strftime('%s',time_stamp)\(metadata) FROM cfurl_cache_response
            \(join) WHERE request_key LIKE '%/mapOverlay/\(product)?%'
            ORDER BY entry_ID DESC
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = TimeZone(secondsFromGMT: 0)
        clock.dateFormat = "yyyy-MM-dd'T'HH:mm'Z'"
        let httpClock = DateFormatter()
        httpClock.locale = Locale(identifier: "en_US_POSIX")
        httpClock.timeZone = TimeZone(secondsFromGMT: 0)
        httpClock.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        var dates = [String: Date]()
        var tiles = [Tile]()
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let key = sqlite3_column_text(statement, 1),
                  let url = URLComponents(string: String(cString: key)), url.path == "/v1/mapOverlay/" + product,
                  let items = url.queryItems else { continue }
            func item(_ name: String) -> String? { items.first { $0.name == name }?.value }
            guard let z = item("z").flatMap(Int.init), (0...15).contains(z),
                  let x = item("x").flatMap(Int.init), let y = item("y").flatMap(Int.init),
                  (0..<(1 << z)).contains(x), (0..<(1 << z)).contains(y) else { continue }
            let cell = WeatherTileID(x: x, y: y, zoom: z)
            guard cell == WeatherTileID(at: point, zoom: z) || area.cells.contains(where: cell.overlaps) else { continue }
            let date: Date
            if let frame = item("frameTime") {
                guard let parsed = dates[frame] ?? clock.date(from: frame) else { continue }
                dates[frame] = parsed
                date = parsed
            } else {
                guard layer == .temperature, item("colorFormat") == "agr" else { continue }
                if let stamp = responseDate(in: statement), let parsed = dates[stamp] ?? httpClock.date(from: stamp) {
                    dates[stamp] = parsed
                    date = parsed
                } else {
                    date = Date(timeIntervalSince1970: sqlite3_column_double(statement, 2))
                }
            }
            guard abs(date.timeIntervalSince(now)) <= tolerance else { continue }
            tiles.append(Tile(id: sqlite3_column_int64(statement, 0), cell: cell, date: date))
        }
        let sql = "SELECT isDataOnFS, receiver_data FROM cfurl_cache_receiver_data WHERE entry_ID = ?"
        var body: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &body, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(body) }

        // A frame can contain several zoom levels and holes left by cache eviction.
        // For temperature, which has no frameTime, group the same cache refresh.
        var cityOnlyFrame: Result?
        var remaining = tiles
        while let nearest = remaining.min(by: { abs($0.date.timeIntervalSince(now)) < abs($1.date.timeIntervalSince(now)) }) {
            let tolerance: TimeInterval = layer == .temperature ? 300 : 0
            let peers = remaining.filter { abs($0.date.timeIntervalSince(nearest.date)) <= tolerance }
            remaining.removeAll { abs($0.date.timeIntervalSince(nearest.date)) <= tolerance }
            let byCell = Dictionary(grouping: peers, by: \.cell)
            let zooms = Set(peers.map(\.cell.zoom)).sorted(by: >)
            let cache = NSCache<NSNumber, TileImage>()
            cache.totalCostLimit = 32 * 1024 * 1024
            var lastTile: (id: Int64, image: TileImage)?
            var unavailable = Set<Int64>()
            func sample(at point: MKMapPoint) -> WeatherMapPatch.Pixel? {
                for zoom in zooms {
                    let cell = WeatherTileID(at: point, zoom: zoom)
                    guard let records = byCell[cell] else { continue }
                    let u = point.x / cell.width - floor(point.x / cell.width)
                    let v = point.y / cell.width - Double(cell.y)
                    for tile in records where !unavailable.contains(tile.id) {
                        if let lastTile, lastTile.id == tile.id {
                            if let pixel = lastTile.image.sample(u, v) { return pixel }
                            continue
                        }
                        let key = NSNumber(value: tile.id)
                        let image: TileImage
                        if let existing = cache.object(forKey: key) {
                            image = existing
                        } else {
                            sqlite3_reset(body)
                            sqlite3_bind_int64(body, 1, tile.id)
                            guard sqlite3_step(body) == SQLITE_ROW,
                                  let data = data(in: body, directory: directory),
                                  let loaded = TileImage(data: data, layer: layer) else {
                                unavailable.insert(tile.id)
                                continue
                            }
                            image = loaded
                            cache.setObject(image, forKey: key, cost: image.bytes.count)
                        }
                        lastTile = (tile.id, image)
                        if let pixel = image.sample(u, v) { return pixel }
                    }
                }
                return nil
            }
            if let (frame, covered) = render(nearest.date, Array(byCell.keys), point, sample(at:)) {
                if covered { return frame }
                if cityOnlyFrame == nil { cityOnlyFrame = frame }
            }
        }
        return cityOnlyFrame
    }

    private static func responseDate(in statement: OpaquePointer?) -> String? {
        guard let bytes = sqlite3_column_blob(statement, 3) else { return nil }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 3)))
        guard let archive = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let fields = archive["Array"] as? [Any] else { return nil }
        for case let headers as [String: Any] in fields {
            if let date = headers.first(where: { $0.key.caseInsensitiveCompare("Date") == .orderedSame })?.value as? String {
                return date
            }
        }
        return nil
    }

    private static func data(in statement: OpaquePointer?, directory: URL) -> Data? {
        if sqlite3_column_int(statement, 0) != 0 {
            guard let text = sqlite3_column_text(statement, 1) else { return nil }
            let name = String(cString: text)
            guard UUID(uuidString: name) != nil else { return nil }
            return try? Data(contentsOf: directory.appendingPathComponent("fsCachedData").appendingPathComponent(name))
        }
        let length = Int(sqlite3_column_bytes(statement, 1))
        guard (1...4_194_304).contains(length), let bytes = sqlite3_column_blob(statement, 1) else { return nil }
        return Data(bytes: bytes, count: length)
    }

    private final class TileImage {
        let layer: GlobeLayer
        let width: Int
        let stride: Int
        let bytes: Data
        let littleEndian: Bool

        init?(data: Data, layer: GlobeLayer) {
            self.layer = layer
            if layer == .precipitation {
                guard let result = WeatherMapCache.radar?.decode(data) else { return nil }
                width = result.width
                stride = width
                bytes = result.bytes
                littleEndian = false
            } else {
                // Read the grayscale samples directly. Drawing through a colour space
                // would apply a transfer curve to bytes that encode physical values.
                guard let provider = CGDataProvider(data: data as CFData),
                      let image = CGImage(pngDataProviderSource: provider, decode: nil, shouldInterpolate: false,
                                          intent: .defaultIntent),
                      [256,512].contains(image.width), image.width == image.height,
                      image.colorSpace?.model == .monochrome,
                      image.bitsPerPixel == (layer == .wind ? 16 : 8),
                      image.bitsPerComponent == image.bitsPerPixel,
                      let raw = image.dataProvider?.data else { return nil }
                width = image.width
                stride = image.bytesPerRow
                bytes = raw as Data
                littleEndian = image.bitmapInfo.contains(.byteOrder16Little)
                guard bytes.count >= stride * width else { return nil }
            }
        }

        func sample(_ u: Double, _ v: Double) -> WeatherMapPatch.Pixel? {
            let x = min(width - 1, max(0, Int(u * Double(width))))
            let y = min(width - 1, max(0, Int(v * Double(width))))
            if layer == .wind {
                let i = y * stride + x * 2
                let hi = bytes[i + (littleEndian ? 1 : 0)], lo = bytes[i + (littleEndian ? 0 : 1)]
                let factor = 140.0 * 3.6 / 255
                let east = (127.5 - Double(lo)) * factor, north = (Double(hi) - 127.5) * factor
                return .init(position: min(1, hypot(east,north) / 252), wind: SIMD2(Float(east),Float(north)))
            }
            // Core Image renders the Metal texture bottom-up. PNG provider
            // rows and Web Mercator tile coordinates both start in the north.
            let row = layer == .precipitation ? width - 1 - y : y
            let index = bytes[row * stride + x]
            return index == 255 ? nil : .init(position: Double(index) / 254)
        }
    }

    private static let radar = RadarDecoder()
    private final class RadarDecoder {
        let loader: MTKTextureLoader
        let context: CIContext
        init?() {
            guard let device = MTLCreateSystemDefaultDevice() else { return nil }
            loader = MTKTextureLoader(device: device)
            context = CIContext(mtlDevice: device, options: [.workingColorSpace: NSNull()])
        }
        func decode(_ data: Data) -> (width: Int, bytes: Data)? {
            guard data.starts(with: [0xab,0x4b,0x54,0x58,0x20,0x31,0x31,0xbb]),
                  let texture = try? loader.newTexture(data: data, options: [.SRGB: false]),
                  [256,512].contains(texture.width), texture.height == texture.width,
                  texture.pixelFormat == .astc_8x8_ldr,
                  let image = CIImage(mtlTexture: texture, options: [.colorSpace: NSNull()]) else { return nil }
            var bytes = Data(count: texture.width * texture.height)
            bytes.withUnsafeMutableBytes { ptr in
                context.render(image, toBitmap: ptr.baseAddress!, rowBytes: texture.width,
                               bounds: image.extent, format: .R8, colorSpace: nil)
            }
            return (texture.width, bytes)
        }
    }
}
