import HoverCalendarKit
import SwiftUI

struct FlyoverContentView: View {
    @ObservedObject var store: FlyoverStore
    @State private var mapStyleIndex: Int = 0

    var body: some View {
        HSplitView {
            ZStack {
                FlyoverMetalViewport(store: store)
                    .ignoresSafeArea(.all, edges: .top)

                // Top HUD bar
                VStack {
                    HStack(alignment: .top, spacing: 10) {
                        locationBadge
                        Spacer()
                        controlsCluster
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)

                    Spacer()

                    if let notice = store.exportNotice {
                        Text(notice)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(.black.opacity(0.75), in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
                            .padding(.bottom, 6)
                    }

                    bottomBar
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                }
            }
            .frame(minWidth: 720, minHeight: 540)

            if store.showMapSidebar {
                sidebar
                    .frame(minWidth: 280, idealWidth: 320, maxWidth: 420)
            }
        }
        .background(Color(red: 0.07, green: 0.09, blue: 0.14))
        .preferredColorScheme(.dark)
    }

    private var locationBadge: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                Image(systemName: "building.2.crop.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.cyan)
                Text(store.locationTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                if store.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                }
            }

            HStack(spacing: 8) {
                Text(String(format: "%.5f°, %.5f°", store.anchorLat, store.anchorLon))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.82))
                if let reg = store.activeRegion {
                    Text("r\(reg.regionId) · v\(reg.version)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.cyan.opacity(0.9))
                }
            }

            HStack(spacing: 8) {
                Text(store.statusText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.72))
                if store.skyscraperTileCount > 0 {
                    Text("4D h>0")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.orange, in: Capsule())
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial.opacity(0.92), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
        )
    }

    private var controlsCluster: some View {
        VStack(alignment: .trailing, spacing: 7) {
            HStack(spacing: 6) {
                // Render mode segmented pills
                HStack(spacing: 2) {
                    ForEach(FlyoverRenderMode.allCases) { mode in
                        Button {
                            store.renderMode = mode
                        } label: {
                            Text(mode.label)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(store.renderMode == mode ? .black : .white.opacity(0.88))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    store.renderMode == mode ? Color.cyan : Color.clear,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                        .help(mode.helpText)
                    }
                }
                .padding(3)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))

                // 4D Octree height slice filter (All / h=0 / h>0)
                HStack(spacing: 2) {
                    ForEach(FlyoverHeightFilter.allCases) { flt in
                        Button {
                            store.heightFilter = flt
                        } label: {
                            Text(flt.label)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(store.heightFilter == flt ? .black : .white.opacity(0.85))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 5)
                                .background(
                                    store.heightFilter == flt ? Color.orange : Color.clear,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))

                // Action icon buttons
                HStack(spacing: 4) {
                    iconButton(
                        systemName: store.autoOrbit ? "pause.circle.fill" : "arrow.triangle.2.circlepath.circle",
                        active: store.autoOrbit,
                        help: "Toggle cinematic auto-orbit (Space)"
                    ) {
                        store.autoOrbit.toggle()
                    }
                    iconButton(
                        systemName: "square.and.arrow.down",
                        active: false,
                        help: "Export stitched 3D scene (.obj + .mtl + .png + .ply)"
                    ) {
                        store.exportCurrentScene()
                    }
                    iconButton(
                        systemName: "map",
                        active: store.showMapSidebar,
                        help: "Toggle coverage map sidebar (M)"
                    ) {
                        store.showMapSidebar.toggle()
                    }
                }
                .padding(3)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
            }

            // Detail Zoom & Grid Radius row
            HStack(spacing: 6) {
                HStack(spacing: 3) {
                    Text("LOD")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(.leading, 6)
                    ForEach([UInt32(15), 16, 17, 18, 19], id: \.self) { z in
                        Button {
                            if store.detailZoom != z {
                                store.detailZoom = z
                                store.reloadCurrentLocation()
                            }
                        } label: {
                            Text("z\(z)")
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(store.detailZoom == z ? .black : .white.opacity(0.82))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3.5)
                                .background(
                                    store.detailZoom == z ? Color.white : Color.clear,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))

                HStack(spacing: 3) {
                    ForEach([(UInt32(0), "1×1"), (UInt32(1), "3×3"), (UInt32(2), "5×5")], id: \.0) { rad, lbl in
                        Button {
                            if store.gridRadius != rad {
                                store.gridRadius = rad
                                store.reloadCurrentLocation()
                            }
                        } label: {
                            Text(lbl)
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(store.gridRadius == rad ? .black : .white.opacity(0.82))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3.5)
                                .background(
                                    store.gridRadius == rad ? Color.white : Color.clear,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))
            }
        }
    }

    private func iconButton(
        systemName: String,
        active: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(active ? .cyan : .white.opacity(0.88))
                .frame(width: 26, height: 24)
                .background(active ? Color.white.opacity(0.14) : Color.clear, in: Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var bottomBar: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(FlyoverPreset.curated) { preset in
                        let isSelected = store.locationTitle == preset.title
                        Button {
                            store.selectPreset(preset)
                        } label: {
                            Text(preset.title)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(isSelected ? .black : .white.opacity(0.9))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    isSelected ? Color.white : Color.black.opacity(0.45),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(.white.opacity(isSelected ? 0 : 0.18), lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(preset.subtitle)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .background(.ultraThinMaterial.opacity(0.85), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))

            Text("Drag: Orbit · Shift/Right-Drag: Pan · Scroll/Pinch: Zoom · WASD/QE: Fly · 1–4: Mode · H: h-Slice · Space: Orbit · R: Reset")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.58))
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(.black.opacity(0.42), in: Capsule())
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("World Flyover Map")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("\(store.allRegions.count) regions · Click anywhere to fly")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.65))
                }
                Spacer()
                Picker("", selection: $mapStyleIndex) {
                    Text("Hybrid").tag(0)
                    Text("Sat").tag(1)
                    Text("Map").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 140)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(red: 0.09, green: 0.11, blue: 0.16))

            FlyoverMapView(store: store, mapStyleIndex: $mapStyleIndex)

            // Loaded tiles breakdown
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Loaded 4D Octree Tiles")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    let span = store.elevationSpanMeters
                    Text(String(format: "ΔZ %.0f m", span.1 - span.0))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.cyan)
                }

                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(Array(store.loadedTiles.enumerated()), id: \.offset) { _, tile in
                            HStack(spacing: 6) {
                                Text("h=\(tile.key.h)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(tile.key.h > 0 ? .black : .white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(
                                        tile.key.h > 0 ? Color.orange : Color.blue.opacity(0.6),
                                        in: RoundedRectangle(cornerRadius: 4)
                                    )
                                Text("z\(tile.key.z)/\(tile.key.x)/\(tile.key.y)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.88))
                                Spacer()
                                Text("\(tile.triangleCount) tris")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.6))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .frame(height: 155)
            }
            .padding(10)
            .background(Color(red: 0.08, green: 0.10, blue: 0.15))
        }
    }
}
