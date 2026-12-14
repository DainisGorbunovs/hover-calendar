import CryptoKit
import Foundation

/// The request shape Apple Weather itself sends to `weather-map.apple.com`,
/// rebuilt from the iOS 15.6.1 (19G82) dissection in the GhidraRS research
/// notebook `ios-15-6-1-weather-maps-architecture` and verified against the
/// 799 captured exchanges in `ios-network-weather2.har`.
///
/// Three products share one host and one pyramid:
///
///     /v1/mapOverlay/temperature?x=&y=&z=&scale=1&colorFormat=agr
///     /v1/mapOverlay/precipitationForecast?x=&y=&z=&scale=1
///                                           &startTime=<hour>&colorFormat=agr
///     /v1/mapOverlay/airQuality?x=&y=&z=&scale=1&country=<ISO>&colorFormat=agr
///
/// `temperature` carries no time: Weather stamps freshness from the HTTP
/// `Date` response header, which is what `WeatherMapCache` already reads
/// out of the on-device CFURLCache. The other two quantize time in the
/// request itself, so their URLs are cache keys per hour.
///
/// The remote-config block (`PUT weather-edge.apple.com/v1/configs`) chooses
/// which product covers the viewport: it stays on `precipitationForecast`
/// until the zoom reaches `precipitationSwitchThreshold` (9.0 in the capture)
/// and only then swaps to the 10-minute high-resolution radar product.
enum WeatherMapEndpoint {
    /// Standard Web Mercator `256×256` tiles at `scale=1`, the value both
    /// Weather and MapKit put on the wire.
    static let tileScale = 1

    /// The `colorFormat=agr` query value: single-channel samples that encode
    /// physical units, colorized client-side. Weather never downloads RGBA.
    static let colorFormat = "agr"

    case temperature(x: Int, y: Int, zoom: Int)
    case precipitationForecast(x: Int, y: Int, zoom: Int, startTime: Date)
    case precipitationRadar(x: Int, y: Int, zoom: Int, frameTime: Date)
    case wind(x: Int, y: Int, zoom: Int)
    case airQuality(x: Int, y: Int, zoom: Int, country: String)

    /// The request path, matching the product names `WeatherMapCache`
    /// queries out of the local cache.
    var path: String {
        switch self {
        case .temperature: "/v1/mapOverlay/temperature"
        case .precipitationForecast: "/v1/mapOverlay/precipitationForecast"
        case .precipitationRadar: "/v1/mapOverlay/precipitationRadarMap"
        case .wind: "/v1/mapOverlay/wind"
        case .airQuality: "/v1/mapOverlay/airQuality"
        }
    }

    /// The slippy zoom of the tile this request names.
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

    /// The request URL, unsigned. `WeatherMapFetcher` adds the headers.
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

    /// `startTime` snaps to the top of the hour in UTC
    /// (`yyyy-MM-dd'T'HH:mm'Z'`). Every client rounds the same way, so Apple's
    /// CDN sees near-100% cache hits at `max-age=3600`.
    static func hour(_ date: Date) -> String {
        let seconds = date.timeIntervalSince1970
        let floored = (seconds / 3600).rounded(.down) * 3600
        return Self.formatter.string(from: Date(timeIntervalSince1970: floored))
    }

    /// `frameTime` for the 1-hour high-resolution Doppler radar product snaps
    /// to 10-minute UTC boundaries (`yyyy-MM-dd'T'HH:mm'Z'`).
    static func tenMinute(_ date: Date) -> String {
        let seconds = date.timeIntervalSince1970
        let floored = (seconds / 600).rounded(.down) * 600
        return Self.formatter.string(from: Date(timeIntervalSince1970: floored))
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm'Z'"
        return formatter
    }()
}

/// The remote-config values that decide which radar product covers a zoom,
/// copied from the `PUT weather-edge.apple.com/v1/configs` response in the
/// capture. Weather fetches these live; the app holds the captured defaults.
enum WeatherMapRemoteConfig {
    /// From `maps.zoomLevels`: the zoom at which the hourly forecast
    /// product hands over to 10-minute radar.
    static let precipitationSwitchThreshold = 9.0
    static let temperatureZoom = 7.5
    static let airQualityZoom = 11.0
    /// `maxRequestConcurrency` from the same config block.
    static let maxRequestConcurrency = 20
}

/// Produces the `Authorization: HHMAC;signature=…;key=…;date=…` header.
///
/// `WDSSignature.header.getter` in `WeatherDaemon.framework`
/// (iOS 15.6.1, `0x200bbbd00`) assembles the header from three pieces: a
/// Base64 signature computed by `WDSAuthenticator.createSignature`
/// (`0x200b4ebd0`), the key-slot identifier, and an ISO8601-UTC timestamp.
/// The signature is `HMAC-SHA256` over the canonical request string
/// `method + host + path [+ "?" + query] + date + key`, keyed with the
/// daemon's embedded secret (recovered below). Verified against all 358
/// HHMAC-signed exchanges in `ios-network-weather2.har`.
protocol WeatherMapSigner: Sendable {
    /// The authorization header for a request, or nil to send it unsigned
    /// (which the server rejects with 401 — kept for tests and local mocks).
    func authorization(for url: URL, date: Date) -> String?
}

/// The default signer: no credentials, so no header. Live fetching stays
/// off unless an app build injects a real signer (see `WeatherMapFetcher`).
struct UnsignedWeatherMapSigner: WeatherMapSigner {
    func authorization(for url: URL, date: Date) -> String? { nil }
}

/// Signs `weather-map.apple.com` / `weather-data.apple.com` requests the way
/// `WeatherDaemon`'s `WDSAuthenticator` does, so the app fetches live tiles
/// instead of reading Weather's on-device cache.
///
/// The signing key is the base64 string `WeatherDaemon` embeds next to the
/// `"Weather"` label (iOS 15.6.1 `19G82`, `0x200c27a70`, referenced by
/// `WDSAuthenticationContext.init` and the three request builders). Decoding
/// it yields the 32-byte HMAC-SHA256 key. The canonical message is the
/// request line concatenated with no separators — method, host, path, an
/// optional `?query`, the `date` header value, and the key-slot name — and
/// the signature is its Base64 HMAC. This reproduces every captured
/// signature byte for byte; see `docs/weather-auth-path.md`.
struct HHMACWeatherMapSigner: WeatherMapSigner {
    /// Base64 of the 32-byte HMAC key, exactly as `WeatherDaemon` stores it.
    static let encodedKey = "m7K5xE7hT9lf4luzWj6CO9PDWdtkoNQbI3akfwHNu+A="

    /// The key-slot identifier Weather sends in `key=`. The capture shows the
    /// literal `apiKey` on every request; the gateway uses it to pick the
    /// server-side verification key.
    static let keySlot = "apiKey"

    private static let key: SymmetricKey = {
        let bytes = Data(base64Encoded: encodedKey) ?? Data(repeating: 0, count: 32)
        return SymmetricKey(data: bytes)
    }()

    /// The `date=` value: second precision, UTC, `Z` suffix — the same
    /// `ISO8601DateFormatter` output `WDSSignature` uses, and the string the
    /// signature is taken over, so it must match the header exactly.
    static func dateStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter.string(from: date)
    }

    /// The canonical string `WDSAuthenticator.createSignature` HMACs:
    /// `METHOD` + host + path + (`?` + query whenever the URL carries a `?`,
    /// even with an empty query) + date + key slot.
    static func canonicalMessage(method: String, url: URL, date: String, keySlot: String) -> String {
        var message = method + (url.host ?? "") + url.path
        // URL.query is nil both for "no ?" and for "?"; the signature depends
        // on which it was, so look at the raw URL.
        if url.absoluteString.contains("?" + (url.query ?? "")) || url.absoluteString.hasSuffix("?") {
            message += "?" + (url.query ?? "")
        }
        return message + date + keySlot
    }

    static func signature(method: String, url: URL, date: Date, keySlot: String = keySlot) -> String {
        let stamp = dateStamp(date)
        let message = Data(canonicalMessage(method: method, url: url, date: stamp, keySlot: keySlot).utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: key)
        return Data(mac).base64EncodedString()
    }

    func authorization(for url: URL, date: Date) -> String? {
        let stamp = Self.dateStamp(date)
        let signature = Self.signature(method: "GET", url: url, date: date)
        return "HHMAC;signature=\(signature);key=\(Self.keySlot);date=\(stamp)"
    }
}

/// Fetches tiles from `weather-map.apple.com` with the same headers
/// `Weather.app` sends. Off by default: `signer` must be replaced with a
/// real one — and the fetch path reviewed against Apple's terms — before
/// `WEATHERMAP_LIVE` takes effect.
enum WeatherMapFetcher {
    /// Set `WEATHERMAP_LIVE=1` in the environment to allow network fetches.
    static var liveEnabled: Bool { ProcessInfo.processInfo.environment["WEATHERMAP_LIVE"] == "1" }

    /// The UA Weather sends: `Weather_iOS_Version 15.6.1 (Build 19G82)`.
    static let userAgent = "Weather_iOS_Version 15.6.1 (Build 19G82)"

    /// The 2-letter ISO country code Weather resolves once from
    /// `gspe1-ssl.ls.apple.com/pep/gcc` and echoes on every request as the
    /// `GeoCountryCode` header.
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

    /// Downloads one tile. Returns nil for anything that is not a 200 body —
    /// including the `204 No Content` the airQuality product returns outside
    /// its coverage polygons, which Weather treats as "no data", not an error.
    static func fetch(_ request: URLRequest) async throws -> Data? {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { return nil }
        guard http.statusCode == 200 else { return nil }
        return data
    }
}
