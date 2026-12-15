import Foundation
#if canImport(HoverCalendarKit)
import HoverCalendarKit
#endif

/// The request shape Apple Weather sends to `weather-map.apple.com`;
/// time snapping and HHMAC-SHA256 signing are implemented in `hover-core` (Rust).
enum WeatherMapEndpoint {
    static let tileScale = 1
    static let colorFormat = "agr"

    case temperature(x: Int, y: Int, zoom: Int)
    case precipitationForecast(x: Int, y: Int, zoom: Int, startTime: Date)
    case precipitationRadar(x: Int, y: Int, zoom: Int, frameTime: Date)
    case wind(x: Int, y: Int, zoom: Int)
    case airQuality(x: Int, y: Int, zoom: Int, country: String)

    var path: String {
        switch self {
        case .temperature: "/v1/mapOverlay/temperature"
        case .precipitationForecast: "/v1/mapOverlay/precipitationForecast"
        case .precipitationRadar: "/v1/mapOverlay/precipitationRadarMap"
        case .wind: "/v1/mapOverlay/wind"
        case .airQuality: "/v1/mapOverlay/airQuality"
        }
    }

    var zoom: Int {
        switch self {
        case .temperature(_, _, let zoom),
             .precipitationForecast(_, _, let zoom, _),
             .precipitationRadar(_, _, let zoom, _),
             .wind(_, _, let zoom),
             .airQuality(_, _, let zoom, _):
            return zoom
        }
    }

    func url(countryCode: String) -> URL? {
        let column: Int, row: Int
        switch self {
        case .temperature(let x, let y, _),
             .precipitationForecast(let x, let y, _, _),
             .precipitationRadar(let x, let y, _, _),
             .wind(let x, let y, _),
             .airQuality(let x, let y, _, _):
            column = x; row = y
        }
        var items = [URLQueryItem(name: "x", value: String(column)),
                     URLQueryItem(name: "y", value: String(row)),
                     URLQueryItem(name: "z", value: String(zoom)),
                     URLQueryItem(name: "scale", value: String(Self.tileScale)),
                     URLQueryItem(name: "colorFormat", value: Self.colorFormat)]
        switch self {
        case .precipitationForecast(_, _, _, let start):
            items.append(URLQueryItem(name: "startTime", value: Self.hour(start)))
        case .precipitationRadar(_, _, _, let frame):
            items.append(URLQueryItem(name: "frameTime", value: Self.tenMinute(frame)))
        case .airQuality(_, _, _, let country):
            items.append(URLQueryItem(name: "country", value: country))
        case .temperature, .wind:
            break
        }
        items.append(URLQueryItem(name: "geo", value: countryCode))
        guard var components = URLComponents(string: "https://weather-map.apple.com" + path) else { return nil }
        components.queryItems = items
        return components.url
    }

    static func hour(_ date: Date) -> String {
        weatherSnapHourIso(unixSecs: Int64(floor(date.timeIntervalSince1970)))
    }

    static func tenMinute(_ date: Date) -> String {
        weatherSnapTenMinuteIso(unixSecs: Int64(floor(date.timeIntervalSince1970)))
    }
}

enum WeatherMapRemoteConfig {
    static let precipitationSwitchThreshold = 9.0
    static let temperatureZoom = 7.5
    static let airQualityZoom = 11.0
    static let maxRequestConcurrency = 20
}

protocol WeatherMapSigner: Sendable {
    func authorization(for url: URL, date: Date) -> String?
}

struct UnsignedWeatherMapSigner: WeatherMapSigner {
    func authorization(for url: URL, date: Date) -> String? { nil }
}

struct HHMACWeatherMapSigner: WeatherMapSigner {
    static let encodedKey = "m7K5xE7hT9lf4luzWj6CO9PDWdtkoNQbI3akfwHNu+A="
    static let keySlot = "apiKey"

    static func dateStamp(_ date: Date) -> String {
        weatherHhmacDateStamp(unixSecs: Int64(floor(date.timeIntervalSince1970)))
    }

    static func canonicalMessage(method: String, url: URL, date: String, keySlot: String) -> String {
        weatherHhmacCanonicalMessage(method: method, url: url.absoluteString, dateStamp: date, keySlot: keySlot)
    }

    static func signature(method: String, url: URL, date: Date, keySlot: String = keySlot) -> String {
        weatherHhmacSignature(
            method: method,
            url: url.absoluteString,
            unixSecs: Int64(floor(date.timeIntervalSince1970)),
            keySlot: keySlot
        )
    }

    func authorization(for url: URL, date: Date) -> String? {
        weatherHhmacAuthorizationHeader(
            url: url.absoluteString,
            unixSecs: Int64(floor(date.timeIntervalSince1970))
        )
    }
}

enum WeatherMapFetcher {
    static var liveEnabled: Bool { ProcessInfo.processInfo.environment["WEATHERMAP_LIVE"] == "1" }
    static let userAgent = "Weather_iOS_Version 15.6.1 (Build 19G82)"

    static func countryCode(locale: Locale = .current) -> String {
        (locale.region?.identifier.uppercased().count == 2
            ? locale.region?.identifier.uppercased() : nil) ?? "US"
    }

    static func request(for endpoint: WeatherMapEndpoint,
                       signer: WeatherMapSigner,
                       countryCode: String,
                       date: Date = .now) -> URLRequest? {
        guard let url = endpoint.url(countryCode: countryCode) else { return nil }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(countryCode, forHTTPHeaderField: "GeoCountryCode")
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        if let authorization = signer.authorization(for: url, date: date) {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func fetch(_ request: URLRequest) async throws -> Data? {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return data
    }
}
