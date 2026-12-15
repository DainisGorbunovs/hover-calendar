import MetalKit
import SwiftUI
#if canImport(HoverCalendarKit)
import HoverCalendarKit
#endif

/// Stitched Mercator satellite detail patch loaded on demand in Rust when zoomed past the bundled z=5 map.
struct GlobeSatelliteDetail: Sendable {
    let identity: UUID
    let zoom: UInt32
    let westMx: Double
    let northMy: Double
    let spanMx: Double
    let spanMy: Double
    let width: Int
    let height: Int
    let rgba: Data
}

/// Thread-safe singleton bridge to `hover-core`'s bounded-LRU live Apple Maps satellite tile client.
final class LiveSatelliteTiles: @unchecked Sendable {
    static let shared = LiveSatelliteTiles()
    private let client: FfiLiveSatelliteClient?

    private init() {
        client = try? FfiLiveSatelliteClient()
    }

    func needsDetail(camera: GlobeCamera, viewport: CGSize) -> Bool {
        satelliteNeedsLiveDetail(
            camera: camera.ffi,
            viewportWidthPt: Double(viewport.width),
            viewportHeightPt: Double(viewport.height)
        )
    }

    func load(camera: GlobeCamera, viewport: CGSize) async -> GlobeSatelliteDetail? {
        guard let client else { return nil }
        let cam = camera.ffi
        let w = Double(viewport.width)
        let h = Double(viewport.height)
        return await Task.detached(priority: .userInitiated) {
            guard let detail = client.loadDetail(camera: cam, viewportWidthPt: w, viewportHeightPt: h) else {
                return nil
            }
            return GlobeSatelliteDetail(
                identity: UUID(),
                zoom: detail.zoom,
                westMx: detail.westMx,
                northMy: detail.northMy,
                spanMx: detail.spanMx,
                spanMy: detail.spanMy,
                width: Int(detail.width),
                height: Int(detail.height),
                rgba: detail.rgbaBytes
            )
        }.value
    }
}

struct GlobeMetalView: NSViewRepresentable {
    let camera: GlobeCamera
    let sun: SolarPosition
    let resources: GlobeMetalRenderer.Resources
    let layer: GlobeLayer
    let weather: AppleWeatherField?
    var tiles: GlobeTileField? = nil
    var satellite: GlobeSatelliteDetail? = nil
    let instant: Date

    func makeCoordinator() -> GlobeMetalRenderer {
        GlobeMetalRenderer(resources: resources)
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: resources.device)
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.clearColor = MTLClearColor(red: 0.003, green: 0.005, blue: 0.012, alpha: 1)
        view.preferredFramesPerSecond = 30
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        context.coordinator.camera = camera
        context.coordinator.sun = sun
        context.coordinator.setWeather(weather, at: instant, layer: layer, tiles: tiles)
        context.coordinator.setSatellite(satellite)
        let animated = layer == .wind && (weather != nil || tiles != nil) && !context.environment.accessibilityReduceMotion
        context.coordinator.animateWind = animated
        if view.isPaused == animated { view.isPaused = !animated }
        view.needsDisplay = true
    }
}

final class GlobeMetalRenderer: NSObject, MTKViewDelegate {
    // The immutable pipeline and textures are shared by load-once and draw contexts.
    struct Resources: @unchecked Sendable {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let pipeline: MTLRenderPipelineState
        let borderPipeline: MTLRenderPipelineState
        let day: MTLTexture
        let night: MTLTexture
        let borderVertices: MTLBuffer?
        let borderVertexCount: Int
        let clouds: MTLTexture
        let emptyWeather: MTLTexture
        let colorRamps: MTLTexture
        /// Fades the previous wind trails, then draws particles' moves on top.
        let trailFadePipeline: MTLRenderPipelineState
        let particlePipeline: MTLRenderPipelineState
        /// Stands in for the trails when no wind is drawn.
        let emptyTrail: MTLTexture
        /// Stands in for high-res satellite detail when at overview zoom.
        let emptySatellite: MTLTexture

        init?(dayURL: URL, nightURL: URL, cloudURL: URL) {
            guard let device = MTLCreateSystemDefaultDevice(),
                  let queue = device.makeCommandQueue(),
                  let emptyWeather = device.makeTexture(descriptor: .texture2DDescriptor(
                    pixelFormat: .rgba16Unorm, width: 1, height: 1, mipmapped: false)),
                  let emptyTrail = device.makeTexture(descriptor: .texture2DDescriptor(
                    pixelFormat: .r16Float, width: 1, height: 1, mipmapped: false)),
                  let emptySatellite = device.makeTexture(descriptor: .texture2DDescriptor(
                    pixelFormat: .rgba8Unorm_srgb, width: 1, height: 1, mipmapped: false)),
                  let colorRamps = Self.makeColorRamps(device: device)
            else { return nil }
            self.emptyWeather = emptyWeather
            self.emptyTrail = emptyTrail
            self.emptySatellite = emptySatellite
            self.colorRamps = colorRamps
            var zero = SIMD4<UInt16>.zero
            emptyWeather.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0,
                                 withBytes: &zero, bytesPerRow: MemoryLayout<SIMD4<UInt16>>.stride)
            var noTrail: UInt16 = 0
            emptyTrail.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0,
                               withBytes: &noTrail, bytesPerRow: MemoryLayout<UInt16>.stride)
            var noSatellite: UInt32 = 0
            emptySatellite.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0,
                                   withBytes: &noSatellite, bytesPerRow: 4)
            do {
                let library = try device.makeLibrary(source: GlobeMetalRenderer.shader, options: nil)
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: "globeVertex")
                descriptor.fragmentFunction = library.makeFunction(name: "globeFragment")
                descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb

                let borderDesc = MTLRenderPipelineDescriptor()
                borderDesc.vertexFunction = library.makeFunction(name: "borderVertex")
                borderDesc.fragmentFunction = library.makeFunction(name: "borderFragment")
                borderDesc.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
                borderDesc.colorAttachments[0].isBlendingEnabled = true
                borderDesc.colorAttachments[0].rgbBlendOperation = .add
                borderDesc.colorAttachments[0].alphaBlendOperation = .add
                borderDesc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                borderDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                borderDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
                borderDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

                let fade = MTLRenderPipelineDescriptor()
                fade.vertexFunction = library.makeFunction(name: "trailFadeVertex")
                fade.fragmentFunction = library.makeFunction(name: "trailFadeFragment")
                fade.colorAttachments[0].pixelFormat = .r16Float
                let particles = MTLRenderPipelineDescriptor()
                particles.vertexFunction = library.makeFunction(name: "particleVertex")
                particles.fragmentFunction = library.makeFunction(name: "particleFragment")
                particles.colorAttachments[0].pixelFormat = .r16Float

                let loader = MTKTextureLoader(device: device)
                let options: [MTKTextureLoader.Option: Any] = [
                    .origin: MTKTextureLoader.Origin.topLeft, .SRGB: true, .generateMipmaps: true
                ]
                let lines = dayURL.deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent("WeatherBoundaries.geojson")
                let vectorBorders = Self.borderGeometry(device: device, url: lines)
                borderVertices = vectorBorders?.buffer
                borderVertexCount = vectorBorders?.count ?? 0
                self.device = device
                self.queue = queue
                pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
                borderPipeline = try device.makeRenderPipelineState(descriptor: borderDesc)
                trailFadePipeline = try device.makeRenderPipelineState(descriptor: fade)
                particlePipeline = try device.makeRenderPipelineState(descriptor: particles)
                day = try loader.newTexture(URL: dayURL, options: options)
                night = try loader.newTexture(URL: nightURL, options: options)
                clouds = try loader.newTexture(URL: cloudURL, options: [
                    .origin: MTKTextureLoader.Origin.topLeft, .SRGB: false, .generateMipmaps: true
                ])
            } catch {
                NSLog("Menu Calendar globe: %@", String(describing: error))
                return nil
            }
        }

        /// Build a static 3D unit-sphere vector line buffer from the bundled GeoJSON
        /// coastlines and country borders so they stay razor-sharp at every zoom level.
        private static func borderGeometry(device: MTLDevice, url: URL) -> (buffer: MTLBuffer, count: Int)? {
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let features = json["features"] as? [[String: Any]] else { return nil }
            var vertices: [SIMD4<Float>] = []
            vertices.reserveCapacity(96_000)
            let rad = Double.pi / 180.0
            for feature in features {
                guard let geometry = feature["geometry"] as? [String: Any],
                      let lines = geometry["coordinates"] as? [[[Double]]] else { continue }
                let kind: Float = (feature["id"] as? String == "coastline") ? 1.0 : 0.0
                for line in lines {
                    var prevLon: Double?
                    var prevVec: SIMD4<Float>?
                    for xy in line where xy.count >= 2 {
                        let lon = xy[0]
                        let lat = xy[1]
                        let latR = lat * rad
                        let lonR = lon * rad
                        let cosLat = cos(latR)
                        let vec = SIMD4<Float>(
                            Float(cosLat * cos(lonR)),
                            Float(cosLat * sin(lonR)),
                            Float(sin(latR)),
                            kind
                        )
                        if let pLon = prevLon, let pVec = prevVec, abs(lon - pLon) < 180.0 {
                            vertices.append(pVec)
                            vertices.append(vec)
                        }
                        prevLon = lon
                        prevVec = vec
                    }
                }
            }
            guard !vertices.isEmpty,
                  let buffer = device.makeBuffer(
                    bytes: vertices,
                    length: vertices.count * MemoryLayout<SIMD4<Float>>.stride,
                    options: .storageModeShared
                  )
            else { return nil }
            return (buffer, vertices.count)
        }

        /// One row of colour per weather layer, indexed by `GlobeLayer.rawValue`.
        ///
        /// Each row resamples that layer's ramp across the same value range the
        /// sample texture encodes, so the shader can turn an encoded reading
        /// straight into a colour with a single lookup.
        private static func makeColorRamps(device: MTLDevice) -> MTLTexture? {
            let width = 256
            let rows = GlobeLayer.allCases.count + 1
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm_srgb, width: width, height: rows, mipmapped: false)
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }

            let pixels = WeatherColorScale.rampTextureRGBA8(width: width)
            guard pixels.count == width * rows * 4 else { return nil }
            pixels.withUnsafeBytes { bytes in
                if let address = bytes.baseAddress {
                    texture.replace(region: MTLRegionMake2D(0, 0, width, rows), mipmapLevel: 0,
                                    withBytes: address, bytesPerRow: width * 4)
                }
            }
            return texture
        }
    }

    var camera: GlobeCamera?
    var sun: SolarPosition?
    var animateWind = false
    private let resources: Resources
    private var weatherLayer = GlobeLayer.daylight
    private var cachedTileMode: Float = 0
    private var weatherRegion: WeatherRegion?
    private var weatherCoverage = AppleWeatherField.Coverage.grid
    /// Which fetch the uploaded hours came from.
    private var weatherIdentity: UUID?
    /// One uploaded grid per forecast hour, kept while the region holds still.
    private var frameTextures: [Date: MTLTexture] = [:]
    /// The two hours the globe is drawing between, and how far across it sits.
    private var blend: (earlier: MTLTexture, later: MTLTexture, progress: Float)?
    /// Full-globe fallback texture for live tile mode, reused across pans.
    private var backdropIdentity: UUID?
    private var backdropTexture: MTLTexture?
    /// High-resolution Mercator satellite patch for deep zoom.
    private var satelliteIdentity: UUID?
    private var satelliteTexture: MTLTexture?
    private var satelliteRect: SIMD4<Float> = .zero

    /// Made the first time the wind layer is shown.
    private lazy var particles: WindParticles? = WindParticles(resources: resources)
    private var windField: WindField?
    /// The field the particles were last scattered for. Their trails are
    /// rebuilt when it changes, and carried on smoothly when only the hour does.
    private var particleField: (region: WeatherRegion, coverage: AppleWeatherField.Coverage)?
    private var lastParticleStep: TimeInterval?

    private struct Uniforms {
        var front: SIMD4<Float>
        var east: SIMD4<Float>
        var north: SIMD4<Float>
        var sun: SIMD4<Float>
        var viewport: SIMD4<Float>
        var weatherRegion: SIMD4<Float>
        var weatherState: SIMD4<Float>
        var weatherScale: SIMD4<Float>
        var satelliteRect: SIMD4<Float>
    }

    private struct BorderPassUniforms {
        var color: SIMD4<Float>
        var offset: SIMD2<Float>
        var coastWeight: Float
        var borderWeight: Float
    }

    init(resources: Resources) {
        self.resources = resources
    }

    func setSatellite(_ detail: GlobeSatelliteDetail?) {
        guard let detail else {
            satelliteIdentity = nil
            satelliteTexture = nil
            satelliteRect = .zero
            return
        }
        guard satelliteIdentity != detail.identity else { return }
        let width = detail.width, height = detail.height
        guard width > 0, height > 0, detail.rgba.count == width * height * 4,
              let texture = resources.device.makeTexture(descriptor: .texture2DDescriptor(
                pixelFormat: .rgba8Unorm_srgb, width: width, height: height, mipmapped: true))
        else { return }
        detail.rgba.withUnsafeBytes { bytes in
            if let address = bytes.baseAddress {
                texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                withBytes: address, bytesPerRow: width * 4)
            }
        }
        if let command = resources.queue.makeCommandBuffer(), let blit = command.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            command.commit()
        }
        satelliteIdentity = detail.identity
        satelliteTexture = texture
        satelliteRect = SIMD4(Float(detail.westMx), Float(detail.northMy),
                              Float(detail.spanMx), Float(detail.spanMy))
    }

    func setWeather(_ field: AppleWeatherField?, at instant: Date, layer: GlobeLayer, tiles: GlobeTileField? = nil) {
        weatherLayer = layer
        cachedTileMode = 0
        if let tiles, tiles.layer == layer {
            cachedTileMode = tiles.radar ? 2 : 1
            guard weatherIdentity != tiles.identity else { return }
            let width = tiles.width, height = tiles.height
            guard tiles.pixels.count == width * height,
                  let texture = resources.device.makeTexture(descriptor: .texture2DDescriptor(
                    pixelFormat: .rg16Unorm, width: width, height: height, mipmapped: false)) else { blend = nil; return }
            tiles.pixels.withUnsafeBytes { bytes in
                texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                                withBytes: bytes.baseAddress!, bytesPerRow: width * MemoryLayout<SIMD2<UInt16>>.stride)
            }
            frameTextures.removeAll()
            weatherIdentity = tiles.identity
            weatherRegion = tiles.region
            weatherCoverage = .grid
            if let backdrop = tiles.backdrop {
                if backdropIdentity != backdrop.identity,
                   backdrop.pixels.count == backdrop.width * backdrop.height,
                   let globalTex = resources.device.makeTexture(descriptor: .texture2DDescriptor(
                    pixelFormat: .rg16Unorm, width: backdrop.width, height: backdrop.height, mipmapped: false)) {
                    backdrop.pixels.withUnsafeBytes { bytes in
                        globalTex.replace(region: MTLRegionMake2D(0, 0, backdrop.width, backdrop.height),
                                          mipmapLevel: 0, withBytes: bytes.baseAddress!,
                                          bytesPerRow: backdrop.width * MemoryLayout<SIMD2<UInt16>>.stride)
                    }
                    backdropIdentity = backdrop.identity
                    backdropTexture = globalTex
                }
            } else {
                backdropIdentity = nil
                backdropTexture = nil
            }
            blend = (texture, texture, 0)
            setWind(WindField(region: tiles.region, width: width, height: height, vectors: tiles.vectors),
                    region: tiles.region, coverage: .grid)
            return
        }
        backdropIdentity = nil
        backdropTexture = nil
        guard let field, layer != .daylight, let bracket = field.bracket(at: instant) else {
            blend = nil
            frameTextures.removeAll()
            weatherRegion = nil
            weatherIdentity = nil
            windField = nil
            particleField = nil
            return
        }
        if weatherIdentity != field.identity {
            frameTextures.removeAll()
            weatherIdentity = field.identity
            weatherRegion = field.region
            weatherCoverage = field.coverage
        }
        guard let earlier = texture(for: bracket.earlier),
              let later = texture(for: bracket.later) else {
            blend = nil
            return
        }
        blend = (earlier, later, Float(bracket.progress))

        let wind = layer == .wind ? WindField(region: field.region, earlier: bracket.earlier,
                                              later: bracket.later, progress: bracket.progress) : nil
        setWind(wind, region: field.region, coverage: field.coverage)
    }

    private func setWind(_ wind: WindField?, region: WeatherRegion, coverage: AppleWeatherField.Coverage) {
        windField = wind
        guard let wind else { particleField = nil; return }
        if particleField?.region != region || particleField?.coverage != coverage {
            particles?.warmUp(through: wind, steps: 12)
            particleField = (region, coverage)
            lastParticleStep = nil
        }
    }

    /// Uploads one forecast hour, reusing the grid if it is already on the GPU.
    private func texture(for frame: WeatherFrame) -> MTLTexture? {
        if let existing = frameTextures[frame.date] { return existing }
        let side = WeatherRegion.side
        guard frame.samples.count == side * side,
              let texture = resources.device.makeTexture(descriptor: .texture2DDescriptor(
                pixelFormat: .rgba16Unorm, width: side, height: side, mipmapped: false))
        else { return nil }

        let values = frame.samples.flatMap(\.textureChannels)
        values.withUnsafeBytes { bytes in
            if let address = bytes.baseAddress {
                texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0,
                                withBytes: address, bytesPerRow: side * 4 * MemoryLayout<UInt16>.stride)
            }
        }
        frameTextures[frame.date] = texture
        return texture
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let camera, let sun, let drawable = view.currentDrawable,
              let pass = view.currentRenderPassDescriptor,
              let buffer = resources.queue.makeCommandBuffer() else { return }

        let drawnLayer = weatherLayer

        // Move the wind particles on before the globe samples their trails.
        // With motion reduced they hold still, showing the trails they were
        // warmed up with.
        var trail = resources.emptyTrail
        if drawnLayer == .wind, let windField, let particles {
            if animateWind {
                let now = ProcessInfo.processInfo.systemUptime
                let seconds = lastParticleStep.map { Float(now - $0) } ?? 1 / 30
                lastParticleStep = now
                particles.step(through: windField, seconds: seconds, into: buffer)
            }
            trail = particles.trail
        }
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else {
            // Still commit, so the particles' hold on their segment buffer is released.
            buffer.commit()
            return
        }

        let lat = Float(camera.latitude) * .pi / 180
        let lon = Float(camera.longitude) * .pi / 180
        let solarLat = Float(sun.latitude) * .pi / 180
        let solarLon = Float(sun.longitude) * .pi / 180
        let diameter = Float(2 * GlobeCamera.radius(in: view.drawableSize, zoom: camera.zoom))
        let weatherBounds = (blend == nil ? nil : weatherRegion).map {
            SIMD4(Float($0.north), Float($0.west), Float($0.latitudeSpan), Float($0.longitudeSpan))
        } ?? .zero
        let hasBackdrop = cachedTileMode > 0.5 && backdropTexture != nil
        var uniforms = Uniforms(
            front: [cos(lat) * cos(lon), cos(lat) * sin(lon), sin(lat), 0],
            east: [-sin(lon), cos(lon), 0, 0],
            north: [-sin(lat) * cos(lon), -sin(lat) * sin(lon), cos(lat), 0],
            sun: [cos(solarLat) * cos(solarLon), cos(solarLat) * sin(solarLon), sin(solarLat), 0],
            viewport: [Float(view.drawableSize.width) / diameter, Float(view.drawableSize.height) / diameter, .pi * diameter, Float(camera.zoom)],
            weatherRegion: weatherBounds,
            weatherState: [Float(drawnLayer.rawValue), cachedTileMode,
                           Float(drawnLayer.overlayOpacity), Float(GlobeLayer.allCases.count + 1)],
            weatherScale: [Float(GlobeLayer.wind.domain.upperBound),
                           Float(WeatherSample.windComponentLimit),
                           cachedTileMode > 0.5 ? (hasBackdrop ? 1 : 0) : (blend?.progress ?? 0),
                           blend == nil ? -1 : (weatherCoverage == .point ? 1 : 0)],
            satelliteRect: satelliteTexture == nil ? .zero : satelliteRect
        )

        encoder.setRenderPipelineState(resources.pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(resources.day, index: 0)
        encoder.setFragmentTexture(resources.night, index: 1)
        encoder.setFragmentTexture(resources.clouds, index: 2)
        encoder.setFragmentTexture(blend?.earlier ?? resources.emptyWeather, index: 3)
        encoder.setFragmentTexture(resources.colorRamps, index: 4)
        encoder.setFragmentTexture(hasBackdrop ? (backdropTexture ?? resources.emptyWeather)
                                               : (blend?.later ?? resources.emptyWeather), index: 5)
        encoder.setFragmentTexture(trail, index: 6)
        encoder.setFragmentTexture(satelliteTexture ?? resources.emptySatellite, index: 7)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        if drawnLayer != .daylight, let borderBuffer = resources.borderVertices, resources.borderVertexCount > 0 {
            // Fade coarse 1:50m vector coastlines completely once live high-res satellite
            // shorelines take over (12x..32x), while keeping national borders crisp.
            let zoomF = Float(camera.zoom)
            let coastT = min(1, max(0, (zoomF - 12.0) / 20.0))
            let coastWeight: Float = 1.0 - coastT
            let borderWeight: Float = 0.62
            let pxX = Float(2.0 / max(view.drawableSize.width, 1.0))
            let pxY = Float(2.0 / max(view.drawableSize.height, 1.0))

            encoder.setRenderPipelineState(resources.borderPipeline)
            encoder.setVertexBuffer(borderBuffer, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)

            // Pass 1: subtle dark casing offset by 1px for contrast over bright heat/rain stops.
            var casing = BorderPassUniforms(
                color: SIMD4(0.0, 0.0, 0.0, 0.36),
                offset: SIMD2(pxX * 0.9, -pxY * 0.9),
                coastWeight: coastWeight,
                borderWeight: borderWeight
            )
            encoder.setVertexBytes(&casing, length: MemoryLayout<BorderPassUniforms>.stride, index: 2)
            encoder.setFragmentBytes(&casing, length: MemoryLayout<BorderPassUniforms>.stride, index: 2)
            encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: resources.borderVertexCount)

            // Pass 2: crisp 1px bright coastline & country border linework.
            var line = BorderPassUniforms(
                color: SIMD4(0.95, 0.98, 1.0, 0.64),
                offset: .zero,
                coastWeight: coastWeight,
                borderWeight: borderWeight
            )
            encoder.setVertexBytes(&line, length: MemoryLayout<BorderPassUniforms>.stride, index: 2)
            encoder.setFragmentBytes(&line, length: MemoryLayout<BorderPassUniforms>.stride, index: 2)
            encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: resources.borderVertexCount)
        }
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Vertex {
        float4 position [[position]];
        float2 screen;
    };

    struct Uniforms {
        float4 front, east, north, sun, viewport, weatherRegion, weatherState, weatherScale, satelliteRect;
    };

    vertex Vertex globeVertex(uint index [[vertex_id]]) {
        const float2 triangle[] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
        return { float4(triangle[index], 0, 1), triangle[index] };
    }

    // Wind trails live in the weather region's coordinates: x runs east and
    // y runs south across the region, both from 0 to 1, matching the readings.
    struct TrailVertex {
        float4 position [[position]];
        float2 uv;
    };

    vertex TrailVertex trailFadeVertex(uint index [[vertex_id]]) {
        const float2 triangle[] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
        float2 corner = triangle[index];
        return { float4(corner, 0, 1), float2(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5) };
    }

    // Each step starts from the previous trails, dimmed, so older moves fade.
    fragment float4 trailFadeFragment(TrailVertex input [[stage_in]],
                                      texture2d<float> previous [[texture(0)]],
                                      constant float& survival [[buffer(0)]]) {
        constexpr sampler exact(address::clamp_to_edge, filter::nearest);
        return float4(previous.sample(exact, input.uv).r * survival, 0, 0, 1);
    }

    struct ParticleVertex {
        float4 position [[position]];
    };

    // Each particle's latest move, as a line from where it was to where it is.
    vertex ParticleVertex particleVertex(uint index [[vertex_id]],
                                         const device float2* points [[buffer(0)]]) {
        float2 point = points[index];
        return { float4(point.x * 2.0 - 1.0, 1.0 - point.y * 2.0, 0, 1) };
    }

    fragment float4 particleFragment(ParticleVertex input [[stage_in]]) {
        return float4(1, 0, 0, 1);
    }

    struct BorderPassUniforms {
        float4 color;
        float2 offset;
        float coastWeight;
        float borderWeight;
    };

    struct BorderOut {
        float4 position [[position]];
        float depth;
        float weight;
    };

    vertex BorderOut borderVertex(uint index [[vertex_id]],
                                  const device float4* vertices [[buffer(0)]],
                                  constant Uniforms& globe [[buffer(1)]],
                                  constant BorderPassUniforms& pass [[buffer(2)]]) {
        float4 v = vertices[index];
        float3 p = v.xyz;
        float depth = dot(p, globe.front.xyz);
        float x = dot(p, globe.east.xyz);
        float y = dot(p, globe.north.xyz);
        float2 ndc = float2(x / max(globe.viewport.x, 1e-6), y / max(globe.viewport.y, 1e-6)) + pass.offset;
        float weight = v.w > 0.5 ? pass.coastWeight : pass.borderWeight;
        return { float4(ndc, 0.0, 1.0), depth, weight };
    }

    fragment float4 borderFragment(BorderOut input [[stage_in]],
                                   constant BorderPassUniforms& pass [[buffer(2)]]) {
        float limb = smoothstep(0.015, 0.14, input.depth);
        float alpha = pass.color.a * input.weight * limb;
        if (alpha < 0.004) { discard_fragment(); }
        return float4(pass.color.rgb, alpha);
    }

    float2 earthUV(float3 normal) {
        const float pi = 3.14159265359;
        return float2(0.5 + atan2(normal.y, normal.x) / (2.0 * pi),
                      0.5 - asin(clamp(normal.z, -1.0, 1.0)) / pi);
    }

    float4 weatherColor(float2 earth, constant Uniforms& globe, texture2d<float> weather,
                        texture2d<float> ramps, texture2d<float> weatherLater,
                        texture2d<float> trails, thread float& available, thread float& windStreak) {
        available = 0.0;
        windStreak = 0.0;
        float latitude = 90.0 - earth.y * 180.0;
        float longitude = earth.x * 360.0 - 180.0;
        float offset = fmod(longitude - globe.weatherRegion.y + 360.0, 360.0);
        float2 uv = float2(offset / globe.weatherRegion.w, (globe.weatherRegion.x - latitude) / globe.weatherRegion.z);
        bool inRegion = all(uv >= 0.0) && all(uv <= 1.0);

        // Map the grid boundary to the centers of its first and last samples.
        constexpr sampler field(address::clamp_to_edge, filter::linear);
        float4 reading = float4(0.0);
        if (globe.weatherState.y > 0.5) {
            float2 detailSample = float2(0.0);
            float detailWeight = 0.0;
            if (inRegion) {
                float2 size = float2(weather.get_width(), weather.get_height());
                float2 grid = (uv * (size - 1.0) + 0.5) / size;
                detailSample = weather.sample(field, grid).rg;
                detailWeight = detailSample.y;
                if (globe.weatherScale.z > 0.5) {
                    // Feather the outer 2% of a zoomed box into the global backdrop
                    // so fast pans never show a hard seam between zoom levels.
                    float edgeX = globe.weatherRegion.w >= 359.5 ? 1.0
                        : min(smoothstep(0.0, 0.02, uv.x), smoothstep(0.0, 0.02, 1.0 - uv.x));
                    float edgeY = globe.weatherRegion.z >= 179.5 ? 1.0
                        : min(smoothstep(0.0, 0.02, uv.y), smoothstep(0.0, 0.02, 1.0 - uv.y));
                    detailWeight *= min(edgeX, edgeY);
                }
            }
            if (detailWeight >= 0.999 || globe.weatherScale.z < 0.5) {
                reading.rg = detailSample;
            } else {
                float2 bSize = float2(weatherLater.get_width(), weatherLater.get_height());
                float2 bGrid = (earth * (bSize - 1.0) + 0.5) / bSize;
                float2 baseSample = weatherLater.sample(field, bGrid).rg;
                float dMask = detailSample.y;
                float bMask = baseSample.y;
                float dPos = dMask > 0.0001 ? detailSample.x / dMask : 0.0;
                float bPos = bMask > 0.0001 ? baseSample.x / bMask : 0.0;
                float outMask = max(dMask, bMask);
                float outPos = (dMask > 0.0 && bMask > 0.0)
                    ? mix(bPos, dPos, detailWeight)
                    : (dMask > 0.0 ? dPos : bPos);
                reading.rg = float2(outPos * outMask, outMask);
            }
            available = reading.g;
            if (available <= 0.0001) { return float4(0.0); }
        } else {
            if (!inRegion) { return float4(0.0); }
            float2 size = float2(weather.get_width(), weather.get_height());
            float2 grid = (uv * (size - 1.0) + 0.5) / size;
            // Blend the two forecast hours in stored units, before any colour is
            // chosen, the way Apple's own tweening pass does.
            reading = mix(weather.sample(field, grid),
                          weatherLater.sample(field, grid),
                          globe.weatherScale.z);
            available = 1.0;
        }
        float coverage = available;
        // One place's forecast is drawn as a halo around it, fading well
        // before the region's edge, rather than as though it held across the
        // whole region. The region is close to square on the ground, so a
        // circle in its coordinates is close to a circle on the globe.
        if (globe.weatherScale.w > 0.5) {
            float reach = length((uv - 0.5) * 2.0);
            coverage *= 1.0 - smoothstep(0.3, 0.95, reach);
        }

        // One row of the ramp texture per layer; sRGB sampling returns linear colour.
        constexpr sampler ramp(address::clamp_to_edge, filter::linear);
        float layer = globe.weatherState.x;
        float rampIndex = globe.weatherState.y > 1.5 ? globe.weatherState.w - 1.0 : layer;
        float row = (rampIndex + 0.5) / max(globe.weatherState.w, 1.0);

        float position;
        float streak = 0.0;
        if (layer == 3.0) {
            float limit = max(globe.weatherScale.y, 1.0);
            float ceiling = max(globe.weatherScale.x, 1.0);
            float2 velocity = reading.ba * (2.0 * limit) - limit;
            float speed = length(velocity);
            position = min(speed / ceiling, 1.0);

            // The particles' trails, kept in the same region coordinates.
            if (inRegion) {
                constexpr sampler trailSampler(address::clamp_to_edge, filter::linear);
                streak = smoothstep(0.04, 0.85, trails.sample(trailSampler, uv).r);
            }
        } else {
            position = layer == 1.0 ? reading.r : reading.g;
        }

        if (globe.weatherState.y > 0.5) {
            position = reading.r / max(available, 0.0001);
        }
        float4 swatch = ramps.sample(ramp, float2(position, row));
        if (layer == 3.0) {
            // Keep wind background tint subtle over calm areas and deepen smoothly
            // in stronger wind corridors; streaks composite separately on top.
            windStreak = streak * coverage;
            float speedGain = smoothstep(0.04, 0.55, position);
            float3 windTint = mix(swatch.rgb, float3(0.04, 0.52, 0.94), speedGain * 0.55);
            float washOpacity = mix(0.15, 0.44, speedGain) * (globe.weatherState.z / 0.36);
            return float4(windTint, clamp(washOpacity, 0.0, 0.55) * coverage);
        }
        float opacity = min(1.0, swatch.a * globe.weatherState.z);
        return float4(swatch.rgb, opacity * coverage);
    }

    fragment float4 globeFragment(Vertex input [[stage_in]],
                                  constant Uniforms& globe [[buffer(0)]],
                                  texture2d<float> day [[texture(0)]],
                                  texture2d<float> night [[texture(1)]],
                                  texture2d<float> clouds [[texture(2)]],
                                  texture2d<float> weather [[texture(3)]],
                                  texture2d<float> ramps [[texture(4)]],
                                  texture2d<float> weatherLater [[texture(5)]],
                                  texture2d<float> trails [[texture(6)]],
                                  texture2d<float> satelliteDetail [[texture(7)]]) {
        constexpr sampler imagery(s_address::repeat, t_address::clamp_to_edge,
                                   min_filter::linear, mag_filter::linear, mip_filter::linear);
        const float cloudRadius = 1.009;
        const float3 sky = float3(0.003, 0.005, 0.013);
        float2 disk = input.screen * globe.viewport.xy;
        float distance = length(disk);
        float edgeWidth = max(fwidth(distance), 0.001);
        float3 rimDirection = normalize(globe.east.xyz * disk.x + globe.north.xyz * disk.y
                                        + globe.front.xyz * 0.002);
        float rimSunlight = smoothstep(-0.26, 0.68, dot(rimDirection, globe.sun.xyz));
        float halo = exp(-max(distance - 1.0, 0.0) * 52.0);
        float3 space = sky + halo * mix(float3(0.006, 0.016, 0.041),
                                       float3(0.032, 0.11, 0.24), rimSunlight);
        if (distance > cloudRadius + edgeWidth) {
            return float4(space, 1.0);
        }

        float depth = sqrt(max(0.0001, 1.0 - dot(disk, disk)));
        float3 normal = normalize(globe.front.xyz * depth + globe.east.xyz * disk.x + globe.north.xyz * disk.y);
        float2 uv = earthUV(normal);
        float incidence = dot(normal, globe.sun.xyz);
        // Set the mip level explicitly so the date-line wrap does not create a false seam.
        float footprint = 1.0 / max(globe.viewport.z * max(depth, 0.24), 1.0);
        float terrainLevel = max(0.0, log2(float(day.get_width()) * footprint));
        float lightLevel = max(0.0, log2(float(night.get_width()) * footprint));
        float cloudLevel = max(0.0, log2(float(clouds.get_width()) * footprint));
        float3 terrain = day.sample(imagery, uv, level(terrainLevel)).rgb;
        if (globe.satelliteRect.z > 0.0) {
            float latRad = (0.5 - uv.y) * 3.14159265359;
            if (abs(latRad) < 1.4844222) {
                float my = 0.5 - asinh(tan(latRad)) / (2.0 * 3.14159265359);
                float dx = fract(uv.x - globe.satelliteRect.x);
                float2 suv = float2(dx / globe.satelliteRect.z,
                                    (my - globe.satelliteRect.y) / globe.satelliteRect.w);
                if (all(suv >= 0.0) && all(suv <= 1.0)) {
                    constexpr sampler detailSampler(address::clamp_to_edge,
                                                    min_filter::linear, mag_filter::linear, mip_filter::linear);
                    float detailWorldWidth = float(satelliteDetail.get_width()) / max(globe.satelliteRect.z, 1e-6);
                    float detailLevel = max(0.0, log2(detailWorldWidth * footprint / max(cos(latRad), 0.1)) - 0.5);
                    float edgeX = min(smoothstep(0.0, 0.035, suv.x), smoothstep(0.0, 0.035, 1.0 - suv.x));
                    float edgeY = min(smoothstep(0.0, 0.035, suv.y), smoothstep(0.0, 0.035, 1.0 - suv.y));
                    float4 detail = satelliteDetail.sample(detailSampler, suv, level(detailLevel));
                    terrain = mix(terrain, detail.rgb, detail.a * min(edgeX, edgeY));
                }
            }
        }
        float3 lights = night.sample(imagery, uv, level(lightLevel)).rgb;
        float daylight = smoothstep(-0.105, 0.055, incidence);
        float twilight = 4.0 * daylight * (1.0 - daylight);
        float irradiance = 0.25 + 0.75 * sqrt(saturate(incidence));

        // Hide static NASA clouds when a weather layer is active so real heat/wind/rain
        // layers sit cleanly over satellite geography; in daylight mode, fade clouds past 2.4x-6.5x.
        float cloudFade = globe.weatherState.x > 0.5
            ? 0.0
            : (1.0 - smoothstep(2.4, 6.5, globe.viewport.w));

        // Follow the actual light ray up to the cloud shell to cast a separate shadow on the terrain.
        float lightDistance = sqrt(incidence * incidence + cloudRadius * cloudRadius - 1.0) - incidence;
        float3 shadowDirection = normalize(normal + globe.sun.xyz * lightDistance);
        float shadowCover = smoothstep(0.26, 0.90, clouds.sample(imagery, earthUV(shadowDirection), level(cloudLevel)).r) * cloudFade;
        float cloudShadow = shadowCover * smoothstep(0.0, 0.20, incidence) * 0.33;
        float3 sunlit = (terrain * irradiance + float3(0.002, 0.010, 0.034) * irradiance) * (1.0 - cloudShadow);

        // Water picks up a tight reflection where the viewing and lighting angles meet.
        float3 halfway = normalize(globe.sun.xyz + globe.front.xyz + float3(0.00001));
        float ocean = smoothstep(0.006, 0.028, terrain.b - terrain.g)
            * (1.0 - smoothstep(0.03, 0.11, terrain.g));
        float glint = pow(saturate(dot(normal, halfway)), 64.0) * ocean * daylight * (1.0 - shadowCover);
        sunlit += float3(0.14, 0.23, 0.28) * glint;

        // At space overview, NASA Black Marble city lights glow over dark night terrain.
        // Past ~4.5x zoom, blend smoothly into a realistic nocturnal satellite look:
        // deep midnight-navy water, dark moonlit indigo land/parks, and high-resolution
        // warm golden city-light illumination tracing the actual satellite street grid,
        // bridges, and urban blocks (masked by Black Marble so rural areas/deserts stay dark).
        float deepNight = smoothstep(4.5, 16.0, globe.viewport.w);
        float3 spaceNight = lights * 1.55
                          + terrain * (globe.weatherState.x > 0.5 ? 0.15 : 0.035)
                          + float3(0.002, 0.003, 0.008);
        float3 shadow = spaceNight;
        if (deepNight > 0.001) {
            float nightLuma = dot(terrain, float3(0.2126, 0.7152, 0.0722));
            // Deep midnight-indigo base: dark glassy rivers/ocean and crisp moonlit land/parks.
            float darkWater = max(ocean, 1.0 - smoothstep(0.038, 0.078, nightLuma));
            float3 nightBase = terrain * mix(float3(0.14, 0.20, 0.36), float3(0.06, 0.11, 0.26), darkWater);

            // Use Black Marble strictly as a macro populated-region mask (zero over rural deserts/ocean),
            // then illuminate only razor-sharp satellite urban avenues, rooftops, bridges, and piers.
            float lightsLuma = dot(lights, float3(0.2126, 0.7152, 0.0722));
            float cityMask = smoothstep(0.05, 0.42, lightsLuma);
            float maxC = max(terrain.r, max(terrain.g, terrain.b));
            float minC = min(terrain.r, min(terrain.g, terrain.b));
            float sat = (maxC - minC) / max(maxC, 0.001);
            float greenness = max(0.0, terrain.g - max(terrain.r, terrain.b));
            float urbanSurface = smoothstep(0.085, 0.32, nightLuma)
                               * (1.0 - smoothstep(0.16, 0.42, sat))
                               * (1.0 - smoothstep(0.003, 0.020, greenness))
                               * (1.0 - darkWater);
            float sparkle = pow(urbanSurface, 2.2);
            float3 streetGlow = float3(1.0, 0.56, 0.16) * (urbanSurface * cityMask * 0.10)
                              + float3(1.0, 0.78, 0.42) * (sparkle * cityMask * 0.28);
            float3 deepNightSurface = nightBase + streetGlow;
            shadow = mix(spaceNight, deepNightSurface, deepNight);
        }
        float3 surface = mix(shadow, sunlit, daylight) + twilight * float3(0.025, 0.011, 0.017);
        float air = pow(1.0 - saturate(depth), 3.0);
        surface += air * mix(float3(0.010, 0.023, 0.055), float3(0.05, 0.16, 0.38), rimSunlight);
        float silhouette = 1.0 - smoothstep(1.0 - edgeWidth, 1.0 + edgeWidth, distance);
        float3 scene = mix(space, surface, silhouette);

        if (cloudFade > 0.001) {
            float cloudDepth = sqrt(max(0.0001, cloudRadius * cloudRadius - dot(disk, disk)));
            float3 cloudNormal = normalize(globe.front.xyz * cloudDepth + globe.east.xyz * disk.x + globe.north.xyz * disk.y);
            float cloudSun = dot(cloudNormal, globe.sun.xyz);
            float cloudLight = smoothstep(-0.115, 0.10, cloudSun);
            float mask = clouds.sample(imagery, earthUV(cloudNormal), level(cloudLevel)).r;
            float coverage = smoothstep(0.22, 0.88, mask) * (0.64 + air * 0.13) * cloudFade;
            float3 cloudColor = mix(float3(0.013, 0.022, 0.046),
                                    float3(0.88, 0.94, 1.04) * (0.33 + 0.67 * sqrt(saturate(cloudSun))),
                                    cloudLight);
            float edge = 1.0 - smoothstep(cloudRadius - edgeWidth, cloudRadius + edgeWidth, distance);
            scene = mix(scene, cloudColor, coverage * edge);
        }
        if (globe.weatherState.x > 0.0 && distance < 1.0) {
            float available = 0.0;
            float windStreak = 0.0;
            float4 weatherLayer = float4(0.0);
            if (globe.weatherScale.w >= 0.0) {
                weatherLayer = weatherColor(uv, globe, weather, ramps, weatherLater, trails, available, windStreak);
            }
            // Preserve satellite geography (land vs ocean contrast, mountain relief,
            // rivers, urban structure) directly through every weather heatmap.
            float terrainLuma = dot(terrain, float3(0.2126, 0.7152, 0.0722));
            float relief = clamp(pow(max(terrainLuma, 0.004) / 0.105, 0.38), 0.54, 1.42);
            float landContrast = mix(1.08, 0.70, ocean);
            float geoShade = relief * landContrast;
            float solarLight = mix(0.42, 1.0, daylight);

            float layer = globe.weatherState.x;
            float reliefStrength = layer == 2.0 ? 0.52 : 0.85;
            float3 weatherTint = weatherLayer.rgb * mix(1.0, geoShade, reliefStrength) * solarLight;

            // Gently relax temperature/wind wash opacity when zoomed deep so live
            // Apple Maps satellite imagery shines crisply underneath.
            float zoomRelax = (layer == 1.0)
                ? mix(1.0, 0.82, smoothstep(5.0, 20.0, globe.viewport.w))
                : 1.0;
            float blendAlpha = weatherLayer.a * zoomRelax * silhouette;
            scene = mix(scene, weatherTint, blendAlpha);

            if (windStreak > 0.001) {
                float3 streakColor = mix(float3(0.55, 0.90, 1.0), float3(0.95, 0.99, 1.0), windStreak) * mix(0.65, 1.0, daylight);
                scene = mix(scene, streakColor, min(0.88, windStreak * 0.90) * silhouette);
            }

            float hatch = 1.0 - smoothstep(0.5, 1.5, fmod(input.position.x + input.position.y, 16.0));
            scene = mix(scene, float3(0.46), 0.045 * hatch * (1.0 - available) * silhouette);
        }
        return float4(scene, 1.0);
    }
    """
}
