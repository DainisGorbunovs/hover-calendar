import Foundation
import ImageIO
import MapKit
import Metal
import SQLite3
import XCTest
@testable import MenuCalendar

final class WeatherMapCacheTests: XCTestCase {
    // A synthetic Weather radar tile with an echo in the northern hemisphere
    // and clear sky in the south. ASTC void-extent blocks store a solid RGBA16.
    private func radarTile() -> Data {
        var data = Data([0xab, 0x4b, 0x54, 0x58, 0x20, 0x31, 0x31, 0xbb, 0x0d, 0x0a, 0x1a, 0x0a])
        let header: [UInt32] = [0x04030201, 0, 1, 0, 0x93b7, 0x1908, 256, 256, 0, 0, 1, 1, 0, 16_384]
        for word in header { withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) } }
        for row in 0..<32 {
            let value: UInt8 = row < 16 ? 127 : 0
            for _ in 0..<32 {
                data.append(contentsOf: [0xfc, 0xfd, 255, 255, 255, 255, 255, 255,
                                         value, value, value, value, value, value, 255, 255])
            }
        }
        return data
    }

    func testRadarOrientationUnitsAndFreshness() throws {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.apple2) else {
            throw XCTSkip("The radar tile uses ASTC compression.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bodies = root.appendingPathComponent("fsCachedData")
        try FileManager.default.createDirectory(at: bodies, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let name = UUID().uuidString
        try radarTile().write(to: bodies.appendingPathComponent(name))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("Cache.db").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE cfurl_cache_response(entry_ID INTEGER, request_key TEXT, time_stamp TEXT);
            CREATE TABLE cfurl_cache_blob_data(entry_ID INTEGER, response_object BLOB);
            CREATE TABLE cfurl_cache_receiver_data(entry_ID INTEGER, isDataOnFS INTEGER, receiver_data TEXT);
            INSERT INTO cfurl_cache_response VALUES (1,
              'https://example.invalid/v1/mapOverlay/precipitationRadarMap?x=0&y=0&z=0&frameTime=2026-01-01T12:00Z',
              '2026-01-01 12:00:00');
            INSERT INTO cfurl_cache_receiver_data VALUES (1, 1, '\(name)');
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-01T12:00:00Z"))
        func frame(latitude: Double, after seconds: TimeInterval = 0) -> WeatherMapFrame? {
            let city = WorldClockLocation(name: "Test", timeZone: .gmt, flag: "", latitude: latitude, longitude: 0)
            return WeatherMapCache.frame(layer: .precipitation, city: city,
                                         at: date.addingTimeInterval(seconds), directory: root)
        }
        XCTAssertEqual(frame(latitude: 50)?.reading, "30 dBZ")
        let dry = try XCTUnwrap(frame(latitude: -50))
        XCTAssertEqual(dry.reading, "No echo")
        XCTAssertFalse(dry.patches.isEmpty)
        XCTAssertTrue(dry.patches.allSatisfy { $0.coverageMask == nil })
        XCTAssertNil(frame(latitude: 50, after: 601))
        let city = WorldClockLocation(name: "Test", timeZone: .gmt, flag: "", latitude: 50, longitude: 0)
        let globe = try XCTUnwrap(WeatherMapCache.globe(layer: .precipitation, city: city,
            region: WeatherRegion(camera: GlobeCamera(latitude: 0, longitude: 0, zoom: 1)), at: date, directory: root))
        XCTAssertEqual(globe.reading, "30 dBZ")
        XCTAssertEqual(globe.pixels[globe.width * (globe.height / 4)].x, UInt16.max / 2, accuracy: 1)
        let southern = globe.pixels[globe.width * (3 * globe.height / 4)]
        XCTAssertEqual(southern.x, 0)
        XCTAssertEqual(southern.y, UInt16.max) // Valid dry radar on the globe.
        try FileManager.default.removeItem(at: bodies.appendingPathComponent(name))
        XCTAssertNil(frame(latitude: 50))
    }
    func testPannedViewportCombinesZoomsAndDistinguishesMissingPixels() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bodies = root.appendingPathComponent("fsCachedData")
        try FileManager.default.createDirectory(at: bodies, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("Cache.db").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE cfurl_cache_response(entry_ID INTEGER, request_key TEXT, time_stamp TEXT);
            CREATE TABLE cfurl_cache_blob_data(entry_ID INTEGER, response_object BLOB);
            CREATE TABLE cfurl_cache_receiver_data(entry_ID INTEGER, isDataOnFS INTEGER, receiver_data TEXT);
            """, nil, nil, nil), SQLITE_OK)

        func insert(_ cell: WeatherTileID, id: Int, north: UInt8, south: UInt8) throws -> URL {
            let count = 256 * 128
            let pixels = Data(repeating: north, count: count) + Data(repeating: south, count: count)
            let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
            let image = try XCTUnwrap(CGImage(width: 256, height: 256, bitsPerComponent: 8, bitsPerPixel: 8,
                                               bytesPerRow: 256, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            let name = UUID().uuidString
            let url = bodies.appendingPathComponent(name)
            let output = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(output, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(output))
            let response = try PropertyListSerialization.data(fromPropertyList:
                ["Array": [["Date": "Thu, 01 Jan 2026 12:00:00 GMT"]]], format: .binary, options: 0)
            let hex = response.map { String(format: "%02x", $0) }.joined()
            let sql = """
                INSERT INTO cfurl_cache_blob_data VALUES (\(id), X'\(hex)');
                INSERT INTO cfurl_cache_response VALUES (\(id),
                  'https://example.invalid/v1/mapOverlay/temperature?x=\(cell.x)&y=\(cell.y)&z=\(cell.zoom)&colorFormat=agr',
                  '2025-12-28 08:00:00');
                INSERT INTO cfurl_cache_receiver_data VALUES (\(id), 1, '\(name)');
                """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
            return url
        }

        let parent = WeatherTileID(x: 7, y: 4, zoom: 4)
        let child = WeatherTileID(x: 14, y: 8, zoom: 5)
        let parentURL = try insert(parent, id: 1, north: 90, south: 90)
        _ = try insert(child, id: 2, north: 180, south: 255)
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-01T12:00:00Z"))
        let city = WorldClockLocation(name: "Distant city", timeZone: .gmt, flag: "", latitude: 0, longitude: 150)
        func frame() throws -> WeatherMapFrame {
            try XCTUnwrap(WeatherMapCache.frame(layer: .temperature, city: city, at: date,
                                                viewport: .init(rect: parent.rect), directory: root))
        }
        let full = try frame()
        XCTAssertEqual(full.date, date) // HTTP refresh supersedes the old cache-row insertion date.
        XCTAssertNil(full.reading)  // Rendering elsewhere doesn't require, or invent, a city reading.
        XCTAssertEqual(full.patches.count, 1)
        let patch = try XCTUnwrap(full.patches.first)
        XCTAssertNil(patch.coverageMask)
        let pixels = try XCTUnwrap(patch.image.dataProvider?.data) as Data
        func color(x: Int, y: Int) -> [UInt8] {
            let index = (y * patch.side + x) * 4
            return Array(pixels[index..<(index + 4)])
        }
        XCTAssertNotEqual(color(x: 16, y: 16), color(x: patch.side - 16, y: 16))
        XCTAssertEqual(color(x: 16, y: patch.side * 3 / 8), color(x: patch.side - 16, y: 16)) // Missing child sample uses parent.
        try FileManager.default.removeItem(at: parentURL)
        let sparse = try frame()
        let mask = try XCTUnwrap(sparse.patches.first?.coverageMask?.dataProvider?.data) as Data
        XCTAssertEqual(mask[16 * patch.side + 16], 255)
        XCTAssertEqual(mask[(patch.side * 3 / 8) * patch.side + 16], 0)
        XCTAssertEqual(mask[16 * patch.side + patch.side - 16], 0)
    }

    func testViewportWrapsAcrossDateLine() {
        let world = MKMapRect.world.width
        let viewport = WeatherMapViewport(rect: MKMapRect(x: world * 0.96, y: world * 0.4,
                                                          width: world / 8, height: world / 8))
        XCTAssertEqual(Set(viewport.cells.map(\.x)), [7, 0])
        XCTAssertEqual(Set(viewport.cells.map(\.zoom)), [3])
    }

    func testGlobeForecastFootprintAndPinSample() throws {
        let region = WeatherRegion(camera: GlobeCamera(latitude: 37.77, longitude: -122.42, zoom: 5))
        XCTAssertEqual(region, WeatherRegion(camera: GlobeCamera(latitude: 37.78, longitude: -122.41, zoom: 5)))
        let instant = Date(timeIntervalSince1970: 1_800_000_000)
        let samples = (0..<25).map { WeatherSample(temperature: Double($0), precipitation: 0, east: 4, north: 2) }
        let field = AppleWeatherField(region: region, frames: [WeatherFrame(date: instant, samples: samples)], attribution: nil)
        let corner = region.coordinate(row: 1, column: 3)
        let place = WorldClockLocation(name: "Pin", timeZone: .gmt, flag: "", latitude: corner.latitude, longitude: corner.longitude)
        XCTAssertEqual(try XCTUnwrap(field.sample(at: place, instant: instant)).temperature, 8, accuracy: 0.00001)
        XCTAssertLessThanOrEqual(WeatherRegion(camera: GlobeCamera(latitude: 80, longitude: 540, zoom: 1)).north, 90)
    }

}
