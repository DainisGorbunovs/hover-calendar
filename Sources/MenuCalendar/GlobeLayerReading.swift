import SwiftUI

struct GlobeLayerReading: View {
    let layer: GlobeLayer
    var precipitationMode: PrecipitationMode = .oneHour
    let forecast: GlobeForecast?
    let city: WorldClockLocation
    let date: Date
    let citySample: WeatherSample?

    private var heading: String {
        layer == .precipitation ? "\(layer.title) · \(precipitationMode.shortTitle)" : layer.title
    }

    /// The current temperature, plus the day's high–low when the store holds
    /// today's hours for this city — the pair Apple's own city marker shows.
    private func temperatureReading(_ sample: WeatherSample) -> String {
        let current = layer.reading(sample)
        guard layer == .temperature,
              let range = AppleWeatherStore.dailyRange(nearLatitude: city.latitude,
                                                      longitude: city.longitude),
              range.high > range.low
        else { return current }
        return "\(current) · \(Int(range.low.rounded()))–\(Int(range.high.rounded()))°"
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(heading).font(.system(size: 9, weight: .semibold))
            switch forecast {
            case .live(let field):
                if let reading = citySample ?? field.sample(at: city, instant: date) {
                    Text(layer == .temperature ? temperatureReading(reading) : layer.reading(reading))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                }
                if let attribution = field.attribution {
                    Link(destination: attribution.legalPageURL) {
                        AsyncImage(url: attribution.combinedMarkLightURL) { image in
                            image.resizable().scaledToFit().frame(height: 9)
                        } placeholder: { Text(attribution.serviceName) }
                    }
                }
            case .tiles(let field):
                if let reading = field.reading {
                    Text(reading).font(.system(size: 12, weight: .semibold).monospacedDigit())
                }
                Link("Apple Weather", destination: URL(string: "https://weatherkit.apple.com/legal-attribution.html")!)
                if field.source == .cache {
                    Text("Cached · " + field.date.formatted(date: .omitted, time: .shortened))
                }
            case .unavailable:
                Text(AppleWeatherService.entitled ? "Forecast unavailable" : "No cached coverage")
            case nil:
                if let citySample {
                    Text(layer == .temperature ? temperatureReading(citySample) : layer.reading(citySample))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    Link("Apple Weather", destination: URL(string: "https://weatherkit.apple.com/legal-attribution.html")!)
                } else {
                    Text("Loading…")
                }
            }
        }
        .font(.system(size: 8))
        .foregroundStyle(.white)
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(Color(white: 0.095).opacity(0.88), in: RoundedRectangle(cornerRadius: 6))
    }
}
