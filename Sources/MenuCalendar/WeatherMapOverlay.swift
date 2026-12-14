import ImageIO
import MapKit

/// A north-up raster in MapKit's Mercator coordinates. Wind vectors are km/h
/// east and north, sampled on the same rectangle as the colours.
final class WeatherMapPatch: NSObject, MKOverlay {
    let boundingMapRect: MKMapRect
    var coordinate: CLLocationCoordinate2D { boundingMapRect.origin.coordinate }
    let image: CGImage
    // Alpha marks data availability independently of weather colour. A dry
    // radar pixel is transparent in the image but opaque in the coverage mask.
    let coverageMask: CGImage?
    let vectors: [SIMD2<Float>]
    let side: Int

    struct Pixel {
        var position: Double
        var wind = SIMD2<Float>.zero
    }

    init?(rect: MKMapRect, side: Int, stops: [WeatherColorScale.Stop], layer: GlobeLayer,
          value: (Double) -> Double, sample: (Double, Double) -> Pixel?) {
        boundingMapRect = rect
        self.side = side
        let isWind = layer == .wind
        let weatherTemperature = layer == .temperature && ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27
        let ramp = (0..<256).map { i in
            var swatch = WeatherColorScale.color(in: stops, at: value(Double(i) / 255))
            if weatherTemperature {
                // Weather uses hard light at 75%. AppKit's PNG tile path
                // composites normally even when its renderer reports mode 9.
                // Apply the hard-light transfer against the measured midpoint
                // of Weather's dark land and sea colours (sRGB). MapKit still
                // contributes the local coastline detail with its 25% share.
                func hardLight(_ source: Double, over background: Double) -> Double {
                    let base = background / 255
                    return source <= 0.5 ? 2 * source * base : 1 - 2 * (1 - source) * (1 - base)
                }
                swatch.r = hardLight(swatch.r, over: 80)
                swatch.g = hardLight(swatch.g, over: 82)
                swatch.b = hardLight(swatch.b, over: 86)
            }
            return swatch
        }
        var coverage = [UInt8](repeating: 0, count: side * side)
        var covered = 0
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        var wind = isWind ? [SIMD2<Float>](repeating: .zero, count: side * side) : []
        for row in 0..<side {
            guard !Task.isCancelled else { return nil }
            for column in 0..<side {
                let index = row * side + column
                guard let pixel = sample((Double(column) + 0.5) / Double(side),
                                         (Double(row) + 0.5) / Double(side)) else { continue }
                coverage[index] = 255
                covered += 1
                let color = ramp[Int((min(1, max(0, pixel.position)) * 255).rounded())]
                let alpha = min(1, max(0, color.a))
                let scale = 255 * alpha
                rgba[4 * index] = UInt8((color.r * scale).rounded())
                rgba[4 * index + 1] = UInt8((color.g * scale).rounded())
                rgba[4 * index + 2] = UInt8((color.b * scale).rounded())
                rgba[4 * index + 3] = UInt8(scale.rounded())
                if isWind { wind[index] = pixel.wind }
            }
        }
        guard covered > 0 else { return nil }
        if covered == coverage.count {
            coverageMask = nil
        } else {
            // A device-gray image passed to CGContext.clip(to:mask:) admits
            // white pixels (covered) and excludes black pixels (missing).
            guard let source = CGDataProvider(data: Data(coverage) as CFData),
                  let mask = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8,
                                     bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: [], provider: source, decode: nil, shouldInterpolate: false,
                                     intent: .defaultIntent) else { return nil }
            coverageMask = mask
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: .init(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        self.image = image
        self.vectors = wind
    }

    func wind(at point: MKMapPoint) -> SIMD2<Float>? {
        let rect = boundingMapRect
        let world = MKMapRect.world.width
        let offset = ((rect.midX - point.x) / world).rounded() * world
        let point = MKMapPoint(x: point.x + offset, y: point.y)
        guard !vectors.isEmpty, rect.contains(point) else { return nil }
        let x = min(side - 1, Int((point.x - rect.minX) / rect.width * Double(side)))
        let y = min(side - 1, Int((point.y - rect.minY) / rect.height * Double(side)))
        return vectors[y * side + x]
    }

    static func forecast(field: AppleWeatherField, layer: GlobeLayer, at date: Date) -> WeatherMapPatch? {
        guard field.coverage == .grid, let hours = field.bracket(at: date), let stops = layer.colorStops else { return nil }
        let region = field.region
        let top = MKMapPoint(CLLocationCoordinate2D(latitude: region.north, longitude: 0)).y
        let bottom = MKMapPoint(CLLocationCoordinate2D(latitude: region.north - region.latitudeSpan, longitude: 0)).y
        let world = MKMapRect.world.width
        let rect = MKMapRect(x: (region.west + 180) / 360 * world, y: top,
                             width: region.longitudeSpan / 360 * world, height: bottom - top)
        let side = WeatherRegion.side
        guard hours.earlier.samples.count == side * side, hours.later.samples.count == side * side else { return nil }
        let grid = zip(hours.earlier.samples, hours.later.samples).map { a, b in
            func components(_ s: WeatherSample) -> SIMD4<Double> {
                SIMD4(s.temperature, s.precipitation, s.east, s.north)
            }
            return components(a) + (components(b) - components(a)) * hours.progress
        }
        return WeatherMapPatch(rect: rect, side: 144, stops: stops, layer: layer,
                               value: layer.value(at:)) { u, v in
            let latitude = MKMapPoint(x: 0, y: top + v * rect.height).coordinate.latitude
            let t = min(1, max(0, (region.north - latitude) / region.latitudeSpan))
            let x = u * Double(side - 1), y = t * Double(side - 1)
            let i = min(Int(x), side - 2), j = min(Int(y), side - 2)
            let across = x - Double(i), down = y - Double(j)
            let a = grid[j * side + i] * (1 - across) + grid[j * side + i + 1] * across
            let b = grid[(j + 1) * side + i] * (1 - across) + grid[(j + 1) * side + i + 1] * across
            let s = a * (1 - down) + b * down
            let physical = layer == .temperature ? s.x : layer == .precipitation ? s.y : hypot(s.z, s.w)
            return Pixel(position: layer.encode(physical),
                         wind: SIMD2(Float(s.z), Float(s.w)))
        }
    }
}

final class WeatherPatchRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let patch = overlay as? WeatherMapPatch else { return }
        let box = rect(for: patch.boundingMapRect)
        context.saveGState()
        context.translateBy(x: box.minX, y: box.maxY)
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .high
        context.draw(patch.image, in: CGRect(origin: .zero, size: box.size))
        context.restoreGState()
    }
}


/// Hand the heat field to MapKit as raster tiles, as Weather does. MapKit
/// composites this layer with the base map before placing its city labels.
final class TemperatureTileOverlay: MKTileOverlay {
    private let patches: [WeatherMapPatch]

    init(patches: [WeatherMapPatch]) {
        self.patches = patches
        super.init(urlTemplate: nil)
        canReplaceMapContent = false
    }

    override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
        guard (0...30).contains(path.z) else { result(nil, nil); return }
        let rect = WeatherTileID(x: path.x, y: path.y, zoom: path.z).rect
        let sources = patches.filter { $0.boundingMapRect.intersects(rect) }
        guard !sources.isEmpty else { result(nil, nil); return }
        let side = path.contentScaleFactor > 1 ? 512 : 256
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            result(nil, CocoaError(.coderInvalidValue))
            return
        }
        let scale = Double(side) / rect.width
        context.interpolationQuality = .high
        for patch in sources {
            let area = patch.boundingMapRect
            let destination = CGRect(x: (area.minX - rect.minX) * scale, y: (rect.maxY - area.maxY) * scale,
                                     width: area.width * scale, height: area.height * scale)
            context.draw(patch.image, in: destination)
        }
        let data = NSMutableData()
        guard let image = context.makeImage(),
              let output = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
            result(nil, CocoaError(.coderInvalidValue))
            return
        }
        CGImageDestinationAddImage(output, image, nil)
        if CGImageDestinationFinalize(output) { result(data as Data, nil) }
        else { result(nil, CocoaError(.coderInvalidValue)) }
    }
}
