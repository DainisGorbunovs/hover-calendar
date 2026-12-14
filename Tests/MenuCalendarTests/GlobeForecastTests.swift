import CoreGraphics
import Foundation
import ImageIO
import MapKit
import simd
import XCTest
@testable import MenuCalendar

final class GlobeForecastTests: XCTestCase {
    private func makeGrayscale8PNG(width: Int = 256, height: Int = 256, pixel: (Int, Int) -> UInt8) throws -> Data {
        var raw = Data(count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                raw[y * width + x] = pixel(x, y)
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: raw as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func makeGrayscale16PNG(width: Int = 256, height: Int = 256, pixel: (Int, Int) -> (UInt8, UInt8)) throws -> Data {
        var raw = Data(count: width * height * 2)
        for y in 0..<height {
            for x in 0..<width {
                let (hi, lo) = pixel(x, y)
                let i = (y * width + x) * 2
                raw[i] = hi
                raw[i + 1] = lo
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: raw as CFData))
        let info = CGBitmapInfo.byteOrder16Big
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 16,
            bytesPerRow: width * 2, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: info,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func makeUstarTar(entries: [(name: String, data: Data)]) -> Data {
        var archive = Data()
        for entry in entries {
            var header = Data(count: 512)
            let nameBytes = Array(entry.name.utf8.prefix(99))
            header.replaceSubrange(0..<nameBytes.count, with: nameBytes)
            let sizeOctal = String(format: "%011o", entry.data.count)
            let sizeBytes = Array(sizeOctal.utf8)
            header.replaceSubrange(124..<(124 + sizeBytes.count), with: sizeBytes)
            header.replaceSubrange(257..<262, with: Array("ustar".utf8))
            archive.append(header)
            archive.append(entry.data)
            let rem = entry.data.count % 512
            if rem != 0 { archive.append(Data(count: 512 - rem)) }
        }
        archive.append(Data(count: 1024))
        return archive
    }

    func testTemperatureLiveFieldResamplesMercatorToEquirectangularAndReadsCityPin() throws {
        // Encode a latitude-dependent temperature gradient across a z=0 Mercator tile:
        // pixel (0, 0) at 85°N is -28°C (byte 33), while London (51.5074°N, -0.1278°E)
        // sits around Mercator row 85 (~11°C, byte 137) and Equator is warm (~25°C, byte 174).
        let world = MKMapRect.world.width
        func byteForLatitude(_ lat: Double) -> UInt8 {
            // 25°C at equator dropping linearly with |lat| to -28°C near 85°N
            let celsius = 25.0 - abs(lat) / 85.0 * 53.0
            let position = GlobeLayer.temperature.encode(celsius)
            return UInt8(min(254, max(0, (position * 254).rounded())))
        }
        let tile = try makeGrayscale8PNG { _, y in
            let mapY = (Double(y) + 0.5) / 256.0 * world
            let lat = MKMapPoint(x: 0, y: mapY).coordinate.latitude
            return byteForLatitude(lat)
        }

        let london = WorldClockLocation(name: "London", timeZone: .gmt, flag: "", latitude: 51.5074, longitude: -0.1278)
        let region = WeatherRegion(camera: GlobeCamera(latitude: london.latitude, longitude: london.longitude, zoom: 1.02))
        let field = try XCTUnwrap(GlobeForecasts.assembleLiveField(
            layer: .temperature, region: region, city: london, zoom: 0,
            tiles: [WeatherTileID(x: 0, y: 0, zoom: 0): tile]
        ))

        // Regression: pixel buffer must match width * height so Metal uploads the heatmap.
        XCTAssertEqual(field.pixels.count, field.width * field.height)
        XCTAssertEqual(field.source, .live)

        // Regression: London's reading must reflect London's Mercator location (~ -7°C on this
        // synthetic gradient), NOT pixel (0, 0) (-28°C at the North Pole).
        let expectedLondon = Int((25.0 - abs(london.latitude) / 85.0 * 53.0).rounded())
        XCTAssertEqual(field.reading, "\(expectedLondon)°C")
        XCTAssertNotEqual(field.reading, "-28°C")

        // Verify equirectangular alignment: the row corresponding to London's latitude in the
        // globe texture must sample London's Mercator row (~row 85), not equirectangular row 55.
        let londonRow = Int(((region.north - london.latitude) / region.latitudeSpan * Double(field.height - 1)).rounded())
        let londonCol = Int((((london.longitude - region.west + 360).truncatingRemainder(dividingBy: 360))
                             / region.longitudeSpan * Double(field.width - 1)).rounded())
        let sample = field.pixels[londonRow * field.width + londonCol]
        XCTAssertEqual(sample.y, UInt16.max)
        let sampledCelsius = GlobeLayer.temperature.value(at: Double(sample.x) / Double(UInt16.max))
        XCTAssertEqual(sampledCelsius, Double(expectedLondon), accuracy: 1.0)
    }

    func testMultiTileZoom1AndAntimeridianWrapping() throws {
        // Put distinct temperatures in western vs eastern hemisphere tiles at z=1.
        let westTile = try makeGrayscale8PNG { _, _ in 107 } // ~0°C
        let eastTile = try makeGrayscale8PNG { _, _ in 160 } // ~20°C
        let tiles: [WeatherTileID: Data] = [
            WeatherTileID(x: 0, y: 0, zoom: 1): westTile,
            WeatherTileID(x: 1, y: 0, zoom: 1): eastTile,
            WeatherTileID(x: 0, y: 1, zoom: 1): westTile,
            WeatherTileID(x: 1, y: 1, zoom: 1): eastTile,
        ]

        // Camera near the International Date Line wraps across x=1 (170°E) and x=0 (-170°W).
        let region = WeatherRegion(camera: GlobeCamera(latitude: 20, longitude: 175, zoom: 5))
        let cells = GlobeForecasts.liveTileCells(for: region, zoom: 3)
        let xs = Set(cells.map(\.x))
        XCTAssertTrue(xs.contains(7), "Expected western side of date line (x=7), got \(xs)")
        XCTAssertTrue(xs.contains(0), "Expected eastern side of date line (x=0), got \(xs)")

        let taipei = WorldClockLocation(name: "Taipei", timeZone: .gmt, flag: "", latitude: 25.0330, longitude: 121.5654)
        let overview = WeatherRegion(camera: GlobeCamera(latitude: taipei.latitude, longitude: taipei.longitude, zoom: 1.02))
        let field = try XCTUnwrap(GlobeForecasts.assembleLiveField(
            layer: .temperature, region: overview, city: taipei, zoom: 1, tiles: tiles
        ))
        XCTAssertEqual(field.pixels.count, field.width * field.height)
        XCTAssertEqual(field.reading, "20°C")
    }

    func testPrecipitationForecastTarExtractionAndDecoding() throws {
        // On Apple's logarithmic [0.01, 205] mm/h AGR scale, byte 171 ≈ 8.0 mm/h (Heavy).
        let png = try makeGrayscale8PNG { _, _ in 171 }
        let tar = makeUstarTar(entries: [
            ("frame0", png),
            ("frame1", Data())
        ])
        XCTAssertEqual(GlobeForecasts.extractTilePNG(from: tar), png)
        XCTAssertEqual(GlobeForecasts.extractTilePNG(from: png), png)

        let london = WorldClockLocation(name: "London", timeZone: .gmt, flag: "", latitude: 51.5074, longitude: -0.1278)
        let region = WeatherRegion(camera: GlobeCamera(latitude: london.latitude, longitude: london.longitude, zoom: 1.02))
        let field = try XCTUnwrap(GlobeForecasts.assembleLiveField(
            layer: .precipitation, region: region, city: london, zoom: 0,
            tiles: [WeatherTileID(x: 0, y: 0, zoom: 0): tar]
        ))
        XCTAssertEqual(field.pixels.count, field.width * field.height)
        XCTAssertEqual(field.reading, "8.0 mm/h")
        // Polar cap extends edge coverage cleanly instead of leaving a dark hole at 90°N.
        XCTAssertEqual(field.pixels[0].y, UInt16.max)
    }

    func testWind16BitLiveTileDecodingAndReading() throws {
        // Encode east ≈ +16.8 km/h (lo = 119), north ≈ +12.8 km/h (hi = 134) -> ~21.1 km/h (~13 mph)
        let windPNG = try makeGrayscale16PNG { _, _ in (134, 119) }
        let london = WorldClockLocation(name: "London", timeZone: .gmt, flag: "", latitude: 51.5074, longitude: -0.1278)
        let region = WeatherRegion(camera: GlobeCamera(latitude: london.latitude, longitude: london.longitude, zoom: 1.02))
        let field = try XCTUnwrap(GlobeForecasts.assembleLiveField(
            layer: .wind, region: region, city: london, zoom: 0,
            tiles: [WeatherTileID(x: 0, y: 0, zoom: 0): windPNG]
        ))
        XCTAssertEqual(field.pixels.count, field.width * field.height)
        XCTAssertEqual(field.vectors.count, field.width * field.height)
        XCTAssertEqual(field.reading, "13 mph")
    }

    func testPolarAndHighLatitudeRegionCoversEntireGlobeViewport() {
        let viewport = CGSize(width: 270, height: 221)
        for camLat in [-82.0, -70.0, -45.0, 0.0, 51.5, 70.0, 82.0] {
            for camZoom in [0.78, 1.02, 1.6, 2.5, 3.5, 6.0, 10.0, 14.0] {
                let camera = GlobeCamera(latitude: camLat, longitude: -40.0, zoom: camZoom)
                let region = WeatherRegion(camera: camera)
                let lat = camera.latitude * .pi / 180
                let lon = camera.longitude * .pi / 180
                let front = SIMD3<Double>(cos(lat) * cos(lon), cos(lat) * sin(lon), sin(lat))
                let east = SIMD3<Double>(-sin(lon), cos(lon), 0)
                let north = SIMD3<Double>(-sin(lat) * cos(lon), -sin(lat) * sin(lon), cos(lat))
                let diameter = 2.0 * Double(GlobeCamera.radius(in: viewport, zoom: camera.zoom))
                let vx = Double(viewport.width) / diameter
                let vy = Double(viewport.height) / diameter

                for ix in 0...10 {
                    for iy in 0...10 {
                        let sx = -1.0 + 2.0 * Double(ix) / 10.0
                        let sy = -1.0 + 2.0 * Double(iy) / 10.0
                        let dx = sx * vx, dy = sy * vy
                        let d2 = dx * dx + dy * dy
                        guard d2 < 0.999 else { continue }
                        let depth = sqrt(max(0.0001, 1.0 - d2))
                        let n = simd_normalize(front * depth + east * dx + north * dy)
                        let pLat = asin(min(1, max(-1, n.z))) * 180 / .pi
                        let pLon = atan2(n.y, n.x) * 180 / .pi
                        let offset = ((pLon - region.west).truncatingRemainder(dividingBy: 360) + 360)
                            .truncatingRemainder(dividingBy: 360)
                        let u = offset / region.longitudeSpan
                        let v = (region.north - pLat) / region.latitudeSpan
                        XCTAssertTrue((0...1).contains(u) && (0...1).contains(v),
                                      "Uncovered viewport point at camLat=\(camLat) zoom=\(camZoom) p=(\(pLat),\(pLon)) uv=(\(u),\(v)) region=(\(region.north),\(region.west),\(region.latitudeSpan),\(region.longitudeSpan))")
                    }
                }
            }
        }
    }
}
