import Foundation
import XCTest
@testable import MenuCalendar

/// The request shapes Apple Weather sends to weather-map.apple.com, checked
/// against the iOS 15.6.1 (19G82) capture in
/// `ios-15-6-1-weather-maps-architecture`.
final class WeatherMapEndpointTests: XCTestCase {
    func testTemperatureURLMatchesTheCapture() throws {
        // HAR entry #336: ?x=64&y=45&z=7&scale=1&colorFormat=agr
        let url = try XCTUnwrap(WeatherMapEndpoint.temperature(x: 64, y: 45, zoom: 7)
            .url(countryCode: "GB"))
        let items = try XCTUnwrap(URLComponents(string: url.absoluteString)?.queryItems)
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        XCTAssertEqual(url.host, "weather-map.apple.com")
        XCTAssertEqual(url.path, "/v1/mapOverlay/temperature")
        XCTAssertEqual(value("x"), "64")
        XCTAssertEqual(value("y"), "45")
        XCTAssertEqual(value("z"), "7")
        XCTAssertEqual(value("scale"), "1")
        XCTAssertEqual(value("colorFormat"), "agr")
        // Temperature carries no time parameter; freshness comes from the
        // HTTP Date header, which is all WeatherMapCache reads today.
        XCTAssertNil(value("startTime"))
    }

    func testPrecipitationStartTimeSnapsToTheHour() throws {
        // HAR entry: captured 2026-12-13T18:38Z, request carried
        // startTime=2026-12-13T15:00Z after the 4-hour forecast offset.
        // The endpoint itself only rounds to the hour.
        let capture = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-13T18:38:00Z"))
        let hour = WeatherMapEndpoint.hour(capture)
        XCTAssertEqual(hour, "2026-12-13T18:00Z")
        // The same hour always produces the same key, so the CDN caches it,
        // and the next hour produces a different one.
        XCTAssertEqual(hour, WeatherMapEndpoint.hour(capture.addingTimeInterval(21 * 60)))
        XCTAssertNotEqual(hour, WeatherMapEndpoint.hour(capture.addingTimeInterval(60 * 60)))
    }

    func testPrecipitationAndAirQualityURLs() throws {
        let start = Date(timeIntervalSince1970: 1_797_010_000)
        let rain = try XCTUnwrap(WeatherMapEndpoint.precipitationForecast(x: 14, y: 6, zoom: 5, startTime: start)
            .url(countryCode: "GB"))
        XCTAssertEqual(rain.path, "/v1/mapOverlay/precipitationForecast")
        let air = try XCTUnwrap(WeatherMapEndpoint.airQuality(x: 14, y: 6, zoom: 5, country: "GB")
            .url(countryCode: "GB"))
        XCTAssertEqual(air.path, "/v1/mapOverlay/airQuality")
        let airItems = try XCTUnwrap(URLComponents(string: air.absoluteString)?.queryItems)
        XCTAssertTrue(airItems.contains { $0.name == "country" && $0.value == "GB" })
        let wind = try XCTUnwrap(WeatherMapEndpoint.wind(x: 1, y: 0, zoom: 1).url(countryCode: "US"))
        XCTAssertEqual(wind.path, "/v1/mapOverlay/wind")
        let windItems = try XCTUnwrap(URLComponents(string: wind.absoluteString)?.queryItems)
        XCTAssertTrue(windItems.contains { $0.name == "colorFormat" && $0.value == "agr" })
        let radarTime = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-14T23:27:00Z"))
        let radar = try XCTUnwrap(WeatherMapEndpoint.precipitationRadar(x: 37, y: 48, zoom: 7, frameTime: radarTime)
            .url(countryCode: "US"))
        XCTAssertEqual(radar.path, "/v1/mapOverlay/precipitationRadarMap")
        let radarItems = try XCTUnwrap(URLComponents(string: radar.absoluteString)?.queryItems)
        XCTAssertTrue(radarItems.contains { $0.name == "frameTime" && $0.value == "2026-12-14T23:20Z" })
    }

    func testRequestHeadersMatchTheCapture() throws {
        struct StubSigner: WeatherMapSigner {
            func authorization(for url: URL, date: Date) -> String? {
                "HHMAC;signature=stub;key=apiKey;date=x"
            }
        }
        let request = try XCTUnwrap(
            WeatherMapFetcher.request(for: .temperature(x: 0, y: 0, zoom: 3),
                                      signer: StubSigner(), countryCode: "GB",
                                      date: Date(timeIntervalSince1970: 0)))
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"),
                       "Weather_iOS_Version 15.6.1 (Build 19G82)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "GeoCountryCode"), "GB")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "gzip, deflate, br")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                       "HHMAC;signature=stub;key=apiKey;date=x")
        // The default signer leaves the request unsigned rather than
        // inventing credentials.
        let plain = try XCTUnwrap(
            WeatherMapFetcher.request(for: .temperature(x: 0, y: 0, zoom: 3),
                                      signer: UnsignedWeatherMapSigner(), countryCode: "US"))
        XCTAssertNil(plain.value(forHTTPHeaderField: "Authorization"))
    }

    /// The HHMAC signer must reproduce WeatherDaemon's signatures byte for
    /// byte. These come from `ios-network-weather2.har` (iOS 15.6.1, 19G82).
    func testHHMACSignerReproducesCapturedSignatures() throws {
        let signer = HHMACWeatherMapSigner()
        // A temperature tile request captured at 2026-12-13T19:00:00Z.
        let url = URL(string: "https://weather-map.apple.com/v1/mapOverlay/temperature?x=64&y=45&z=7&scale=1&colorFormat=agr")!
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-13T19:00:00Z"))
        let header = try XCTUnwrap(signer.authorization(for: url, date: date))
        XCTAssertEqual(header,
            "HHMAC;signature=ITLAB9X9X5DTg32vQNMLhD09PIPr/cX93Dlv8oWOfZ0=;key=apiKey;date=2026-12-13T19:00:00Z")
        // A metadata request whose URL carries a trailing "?" and no query.
        let metadata = URL(string: "https://weather-map.apple.com/v1/mapOverlay/en-US/metadata?")!
        let metadataHeader = try XCTUnwrap(signer.authorization(for: metadata, date: date))
        XCTAssertEqual(metadataHeader,
            "HHMAC;signature=tr3q8IBDQUrUZpAqxcBf20HaSGeVTNYc6IO9rXkbNjY=;key=apiKey;date=2026-12-13T19:00:00Z")
        // The canonical message is method+host+path[?query]+date+key.
        XCTAssertEqual(HHMACWeatherMapSigner.canonicalMessage(method: "GET", url: url,
                        date: "2026-12-13T19:00:00Z", keySlot: "apiKey"),
            "GETweather-map.apple.com/v1/mapOverlay/temperature?x=64&y=45&z=7&scale=1&colorFormat=agr2026-12-13T19:00:00ZapiKey")
    }

    func testRegionZoomCoversTheFootprint() {
        let city = WorldClockLocation(name: "London", timeZone: .init(identifier: "Europe/London")!,
                                       flag: "", latitude: 51.5, longitude: -0.12)
        let region = WeatherRegion(around: city)
        // A snapped city footprint spans at most ~10°; the slippy zoom that
        // covers it is coarse (2–6), matching the capture's z=5 Europe view.
        XCTAssertGreaterThanOrEqual(region.zoom, 2)
        XCTAssertLessThanOrEqual(region.zoom, 6)
        XCTAssertGreaterThan(region.longitudeSpan, 0)
        XCTAssertGreaterThan(region.latitudeSpan, 0)
    }
}
