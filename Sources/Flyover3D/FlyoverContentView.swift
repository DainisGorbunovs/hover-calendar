import AppKit
import HoverCalendarKit
import SwiftUI
import UniformTypeIdentifiers

struct FlyoverContentView: View {
    @ObservedObject var store: FlyoverStore
    @State private var mapStyleIndex: Int = 0

    var body: some View {
        HSplitView {
            ZStack {
                FlyoverMetalViewport(store: store)
                    .ignoresSafeArea(.all, edges: .top)

                // Crosshair cue when picking a 3D landmark for manual 4-point PnP
                if store.isPicking3DLandmark {
                    VStack {
                        HStack(spacing: 8) {
                            Image(systemName: "scope")
                                .foregroundStyle(.orange)
                            Text("Click matching landmark #\((store.pendingManualPairIndex ?? 0) + 1) directly on the 3D city")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.78), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.85), lineWidth: 1.5))
                        .padding(.top, 84)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }

                // Floating HUD overlays
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 10) {
                        locationBadge
                        Spacer()
                        controlsCluster
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)

                    HStack(alignment: .top) {
                        if store.showLocatePanel {
                            locatePhotoDrawer
                                .padding(.leading, 14)
                                .padding(.top, 10)
                        }
                        Spacer()
                        if store.showSplatPanel {
                            gaussianSplatDrawer
                                .padding(.trailing, 14)
                                .padding(.top, 10)
                        }
                    }

                    Spacer()

                    if store.freeFlyMode {
                        freeFlyBar
                            .padding(.bottom, 8)
                    }

                    if store.activeStreetPano != nil || store.streetLoadingStatus != nil {
                        streetViewBar
                            .padding(.bottom, 8)
                    }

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
            .frame(minWidth: 740, minHeight: 560)

            if store.showMapSidebar {
                sidebar
                    .frame(minWidth: 280, idealWidth: 320, maxWidth: 420)
            }
        }
        .background(Color(red: 0.07, green: 0.09, blue: 0.14))
        .preferredColorScheme(.dark)
    }

    // -----------------------------------------------------------------------
    // Top-left location badge
    // -----------------------------------------------------------------------

    private var locationBadge: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "building.2.crop.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.cyan)
                Text(store.locationTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if store.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                }
            }

            HStack(spacing: 6) {
                Text(String(format: "%.5f°, %.5f°", store.anchorLat, store.anchorLon))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.82))
                    .lineLimit(1)
                if let reg = store.activeRegion {
                    Text("r\(reg.regionId)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.cyan.opacity(0.9))
                        .lineLimit(1)
                }
            }

            HStack(spacing: 5) {
                Text(store.statusText)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
                if store.skyscraperTileCount > 0 {
                    Text("h>0")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.black)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange, in: Capsule())
                }
                if !store.streetNodes.isEmpty {
                    Button {
                        store.toggleStreetNodesWithNotice()
                    } label: {
                        Text(store.showStreetNodes
                             ? "\(store.streetNodes.count) orbs"
                             : "Orbs off")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundStyle(store.showStreetNodes ? .cyan : .white.opacity(0.45))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                store.showStreetNodes ? Color.cyan.opacity(0.18) : Color.white.opacity(0.08),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .fixedSize(horizontal: true, vertical: false)
        .background(.ultraThinMaterial.opacity(0.92), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
        )
    }

    // -----------------------------------------------------------------------
    // Top-right toolbar cluster (strictly single-line pills, zero wrapping!)
    // -----------------------------------------------------------------------

    private var controlsCluster: some View {
        VStack(alignment: .trailing, spacing: 6) {
            // Row 1: Render modes + compact action icons
            HStack(spacing: 6) {
                HStack(spacing: 2) {
                    ForEach(FlyoverRenderMode.allCases) { mode in
                        Button {
                            store.renderMode = mode
                        } label: {
                            Text(mode.label)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(store.renderMode == mode ? .black : .white.opacity(0.88))
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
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
                .fixedSize()
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))

                HStack(spacing: 2) {
                    iconButton(
                        systemName: "sparkles",
                        active: store.showSplatPanel || store.isBakingSplat || (store.showGaussianSplat && store.splatGaussianCount > 0),
                        help: "Photorealistic 3D Gaussian Splatting (G)"
                    ) {
                        store.showSplatPanel.toggle()
                    }
                    iconButton(
                        systemName: "paperplane.fill",
                        active: store.freeFlyMode,
                        help: "Street-to-Sky Free-Fly Camera (F)"
                    ) {
                        store.toggleFreeFlyMode()
                    }
                    iconButton(
                        systemName: "camera.viewfinder",
                        active: store.showLocatePanel,
                        help: "6-DoF Locate Photo"
                    ) {
                        store.showLocatePanel.toggle()
                    }
                    iconButton(
                        systemName: "binoculars.fill",
                        active: store.showStreetNodes || store.activeStreetPano != nil,
                        help: "Toggle Look Around 3D street orbs (L)"
                    ) {
                        store.toggleStreetNodesWithNotice()
                    }
                    iconButton(
                        systemName: store.autoOrbit ? "pause.circle.fill" : "arrow.triangle.2.circlepath.circle",
                        active: store.autoOrbit,
                        help: "Toggle auto-orbit (Space)"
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
                .fixedSize()
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
            }

            // Row 2: Street + optional active 3DGS pill + 4D height slice + compact LOD & Grid pickers
            HStack(spacing: 6) {
                if store.isBakingSplat || store.splatGaussianCount > 0 {
                    Button {
                        store.showSplatPanel.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            if store.isBakingSplat {
                                ProgressView().controlSize(.small).scaleEffect(0.6)
                                Text(String(format: "3DGS %.0f%%", store.splatBakeProgress * 100))
                            } else {
                                Image(systemName: "sparkles")
                                Text(String(format: "3DGS · %.1f dB", store.splatPsnrDb))
                            }
                        }
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundStyle(store.splatGaussianCount > 0 && store.showGaussianSplat ? .black : Color(red: 0.78, green: 0.62, blue: 1.0))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            store.splatGaussianCount > 0 && store.showGaussianSplat
                                ? AnyShapeStyle(Color(red: 0.74, green: 0.56, blue: 1.0))
                                : AnyShapeStyle(.ultraThinMaterial),
                            in: Capsule()
                        )
                        .overlay(Capsule().strokeBorder(Color(red: 0.74, green: 0.56, blue: 1.0).opacity(0.5), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                if !store.streetNodes.isEmpty && store.activeStreetPano == nil {
                    Button {
                        store.flyToStreetLevel()
                    } label: {
                        Label("Fly Street", systemImage: "figure.walk")
                            .font(.system(size: 10.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(.black)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.cyan, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Drop straight into 4K Street ↔ Bird's-Eye Free-Fly (F)")
                }

                // 4D Octree height slice filter
                HStack(spacing: 2) {
                    ForEach(FlyoverHeightFilter.allCases) { flt in
                        Button {
                            store.heightFilter = flt
                        } label: {
                            Text(flt.label)
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(store.heightFilter == flt ? .black : .white.opacity(0.85))
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3.5)
                                .background(
                                    store.heightFilter == flt ? Color.orange : Color.clear,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2.5)
                .fixedSize()
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))

                // Compact LOD zoom menu (Auto z20 Multi-LOD octree + manual fixed zoom z15..z20)
                Menu {
                    Button {
                        if !store.useMultiLod || store.detailZoom != 20 {
                            store.useMultiLod = true
                            store.detailZoom = 20
                            store.reloadCurrentLocation()
                        }
                    } label: {
                        if store.useMultiLod {
                            Label("Auto Multi-LOD (z20 core)", systemImage: "checkmark")
                        } else {
                            Text("Auto Multi-LOD (z20 core)")
                        }
                    }
                    Divider()
                    ForEach([UInt32(15), 16, 17, 18, 19, 20], id: \.self) { z in
                        Button {
                            if store.useMultiLod || store.detailZoom != z {
                                store.useMultiLod = false
                                store.detailZoom = z
                                store.reloadCurrentLocation()
                            }
                        } label: {
                            if !store.useMultiLod && store.detailZoom == z {
                                Label("Fixed z\(z)", systemImage: "checkmark")
                            } else {
                                Text("Fixed z\(z)")
                            }
                        }
                    }
                } label: {
                    Text(store.useMultiLod ? "z20+ ▾" : "z\(store.detailZoom) ▾")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(store.useMultiLod ? .cyan : .white)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4.5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Flyover 3D detail zoom level")

                // Compact grid radius menu
                Menu {
                    ForEach([(UInt32(0), "1×1 tiles"), (UInt32(1), "3×3 tiles"), (UInt32(2), "5×5 tiles")], id: \.0) { rad, lbl in
                        Button {
                            if store.gridRadius != rad {
                                store.gridRadius = rad
                                store.reloadCurrentLocation()
                            }
                        } label: {
                            if store.gridRadius == rad {
                                Label(lbl, systemImage: "checkmark")
                            } else {
                                Text(lbl)
                            }
                        }
                    }
                } label: {
                    Text("\(store.gridRadius == 0 ? "1×1" : (store.gridRadius == 1 ? "3×3" : "5×5")) ▾")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4.5)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Flyover tile grid radius")
            }
        }
    }

    // -----------------------------------------------------------------------
    // Continuous Street-to-Sky Free-Fly HUD Bar & Photorealistic 3DGS Drawer
    // -----------------------------------------------------------------------

    private var freeFlyBar: some View {
        HStack(spacing: 8) {
            Label("Street ↔ Sky", systemImage: "paperplane.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.cyan)
                .lineLimit(1)
                .fixedSize()

            Button {
                store.showStreetMesh.toggle()
            } label: {
                HStack(spacing: 4) {
                    if store.isStreamingStreetMesh {
                        ProgressView().controlSize(.small).scaleEffect(0.55)
                    }
                    Text(store.showStreetMesh
                         ? (store.loadedStreetMeshCount > 0 ? "4K City (\(store.loadedStreetMeshCount))" : "4K City")
                         : "4K Off")
                }
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(store.showStreetMesh ? .black : .white.opacity(0.65))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(store.showStreetMesh ? Color.green : Color.white.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
            .help("Toggle watertight 4K Look Around re-texturing projected directly onto Flyover 3D buildings & roads")

            Button {
                store.toggleNearest360Photo()
            } label: {
                Label("360° Photo", systemImage: "camera.aperture")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(store.activeStreetPano != nil ? .black : .white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(store.activeStreetPano != nil ? Color.cyan : Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            .help("Snap to exact native 360° Look Around photo at nearest stop (press WASD to glide back into 3D)")

            Button {
                store.flyToStreetLevel()
            } label: {
                Label("Street", systemImage: "figure.walk")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)

            Button {
                store.flyToBirdsEye()
            } label: {
                Label("Bird's-Eye", systemImage: "airplane")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)

            Text("WASD · E/Space ↑ · Q/C ↓ · Drag look · Shift 3×")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.68))
                .lineLimit(1)

            Button {
                store.exitFreeFlyMode()
            } label: {
                Text("Orbit")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.black)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.white, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial.opacity(0.95), in: Capsule())
        .overlay(Capsule().strokeBorder(.cyan.opacity(0.45), lineWidth: 1))
    }

    private var gaussianSplatDrawer: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Street-to-Sky Photorealism", systemImage: "sparkles")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
                Button {
                    store.showSplatPanel = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
            }

            // Instant Watertight 4K Projective Re-Texturing on Flyover 3D Buildings & Roads
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $store.showStreetMesh) {
                    Text("4K Street Re-Texturing on 3D City (Instant)")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .toggleStyle(.switch)
                .controlSize(.mini)

                Text("Fuses z20 Flyover aerials, TSDF street geometry, and 4K Look Around photography with dynamic bus/car masking, tree carving, and view-dependent ULR blending.")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.68))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    Button {
                        store.flyToStreetLevel()
                    } label: {
                        Label("Fly Street", systemImage: "figure.walk")
                            .font(.system(size: 10.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(.black)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(Color.cyan, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        store.toggleNearest360Photo()
                    } label: {
                        Label("360°", systemImage: "camera.aperture")
                            .font(.system(size: 10.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(store.activeStreetPano != nil ? .black : .white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4.5)
                            .background(store.activeStreetPano != nil ? Color.cyan : .white.opacity(0.16), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        store.flyToBirdsEye()
                    } label: {
                        Label("Bird's-Eye", systemImage: "airplane")
                            .font(.system(size: 10.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(.white.opacity(0.16), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 4)

                    if store.loadedStreetMeshCount > 0 {
                        Text("\(store.loadedStreetMeshCount) stops")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.green)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
            }

            Divider().background(.white.opacity(0.15))

            DisclosureGroup("Experimental: Offline 3DGS (.ply)") {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Bakes dynamic-masked flat surfels with joint C3M + MCP4 open-sky supervision.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.white.opacity(0.65))
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        if store.isBakingSplat {
                            Button {
                                store.cancelSplatBake()
                            } label: {
                                Label("Cancel", systemImage: "stop.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                    .lineLimit(1)
                                    .fixedSize()
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.red.opacity(0.85), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        } else {
                            Button {
                                store.bakePhotorealistic3DGSBlock(highQuality: false)
                            } label: {
                                Label("Bake Fast", systemImage: "bolt.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                    .lineLimit(1)
                                    .fixedSize()
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color(red: 0.74, green: 0.56, blue: 1.0), in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                store.bakePhotorealistic3DGSBlock(highQuality: true)
                            } label: {
                                Label("HQ Ultra", systemImage: "wand.and.stars")
                                    .font(.system(size: 11, weight: .semibold))
                                    .lineLimit(1)
                                    .fixedSize()
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.16), in: Capsule())
                                    .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 1))
                            }
                            .buttonStyle(.plain)

                            if store.splatGaussianCount > 0 {
                                Spacer()
                                Button {
                                    store.exportTrainedSplatPLY()
                                } label: {
                                    Label(".ply", systemImage: "square.and.arrow.down")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .lineLimit(1)
                                        .fixedSize()
                                        .foregroundStyle(.white.opacity(0.9))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(.white.opacity(0.12), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if store.isBakingSplat {
                        ProgressView(value: store.splatBakeProgress)
                            .tint(Color(red: 0.74, green: 0.56, blue: 1.0))
                    }

                    if let status = store.splatStatus {
                        Text(status)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.86))
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if store.splatGaussianCount > 0 {
                        HStack(spacing: 6) {
                            Toggle(isOn: $store.showGaussianSplat) {
                                Text("Show Street 3D Gaussian Splats (G)")
                                    .font(.system(size: 10.5))
                            }
                            .toggleStyle(.switch)
                            .controlSize(.mini)

                            if store.splatSampleStreetPose != nil {
                                Spacer()
                                Button {
                                    store.flyToStreetLevel(preferBakedSplat: true)
                                } label: {
                                    Text("Jump to 3DGS")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .lineLimit(1)
                                        .fixedSize()
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Color(red: 0.74, green: 0.56, blue: 1.0), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        Toggle(isOn: $store.splatStandaloneMode) {
                            Text("Pure 3DGS + Look Around Sky (hide mesh)")
                                .font(.system(size: 10.5))
                        }
                        .toggleStyle(.switch)
                        .controlSize(.mini)

                        Toggle(isOn: $store.splatSplitEnabled) {
                            Text("Split Compare (3DGS | Raw Flyover)")
                                .font(.system(size: 10.5))
                        }
                        .toggleStyle(.switch)
                        .controlSize(.mini)

                        if store.splatSplitEnabled {
                            HStack(spacing: 6) {
                                Text("Split")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.white.opacity(0.7))
                                Slider(value: Binding(
                                    get: { Double(store.splatSplitPosition) },
                                    set: { store.splatSplitPosition = Float($0) }
                                ), in: 0.05...0.95)
                            }
                        }
                    }
                }
                .padding(.top, 5)
            }
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.white.opacity(0.85))
        }
        .padding(12)
        .frame(width: 332)
        .background(.ultraThinMaterial.opacity(0.95), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color(red: 0.74, green: 0.56, blue: 1.0).opacity(0.35), lineWidth: 1)
        )
    }

    // -----------------------------------------------------------------------
    // Unified Sky-to-Street Look Around Blend Bar
    // -----------------------------------------------------------------------

    private var streetViewBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "binoculars.fill")
                .foregroundStyle(.cyan)
            Text(store.streetLoadingStatus ?? "Street View")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()

            HStack(spacing: 6) {
                Text("3D")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
                    .fixedSize()
                Slider(value: Binding(
                    get: { Double(store.streetOverlayAlpha) },
                    set: { store.streetOverlayAlpha = Float($0) }
                ), in: 0...1)
                .frame(width: 120)
                Text("Look Around")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.cyan)
                    .lineLimit(1)
                    .fixedSize()
            }

            Button {
                store.exitStreetView()
            } label: {
                Text("Back to Sky")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.black)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.white, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial.opacity(0.95), in: Capsule())
        .overlay(Capsule().strokeBorder(.cyan.opacity(0.4), lineWidth: 1))
    }

    // -----------------------------------------------------------------------
    // 6-DoF "Locate Photo…" Floating Drawer
    // -----------------------------------------------------------------------

    private var locatePhotoDrawer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("6-DoF Photo Localizer", systemImage: "camera.viewfinder")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    store.showLocatePanel = false
                    store.isPicking3DLandmark = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                Button {
                    store.pickQueryPhotoFromDisk()
                } label: {
                    Label(store.queryPhotoImage == nil ? "Choose Photo…" : "Change Photo…", systemImage: "photo")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.cyan, in: Capsule())
                }
                .buttonStyle(.plain)

                if store.queryPhotoImage != nil {
                    Button {
                        store.runAutomaticLocalization()
                    } label: {
                        HStack(spacing: 4) {
                            if store.isLocalizing {
                                ProgressView().controlSize(.small).scaleEffect(0.65)
                            }
                            Text("Auto-Locate")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.orange, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isLocalizing)
                }
            }

            // Interactive photo canvas for inspecting & pinning manual 2D->3D landmarks
            if let cg = store.queryPhotoImage {
                let nsImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Click landmark corners on photo, then click matching corners on 3D city (4+ pins = exact PnP):")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.65))

                    GeometryReader { geo in
                        ZStack(alignment: .topLeading) {
                            Image(nsImage: nsImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onEnded { val in
                                            let nx = max(0, min(1, val.location.x / max(geo.size.width, 1)))
                                            let ny = max(0, min(1, val.location.y / max(geo.size.height, 1)))
                                            store.addPhotoLandmark(normX: nx, normY: ny)
                                        }
                                )

                            ForEach(Array(store.manualPairs.enumerated()), id: \.element.id) { idx, pair in
                                let px = pair.photoNormX * geo.size.width
                                let py = pair.photoNormY * geo.size.height
                                Text("\(idx + 1)")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.black)
                                    .frame(width: 16, height: 16)
                                    .background(pair.worldEnu != nil ? Color.green : Color.orange, in: Circle())
                                    .overlay(Circle().strokeBorder(.white, lineWidth: 1))
                                    .position(x: px, y: py)
                            }
                        }
                    }
                    .frame(height: 155)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.18), lineWidth: 1))

                    HStack(spacing: 6) {
                        let ready = store.manualPairs.filter { $0.worldEnu != nil }.count
                        Button {
                            store.solveManualLocalization()
                        } label: {
                            Text("Solve 6-DoF (\(ready) pins)")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(ready >= 4 ? .black : .white.opacity(0.45))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(ready >= 4 ? Color.green : Color.white.opacity(0.1), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(ready < 4)

                        if !store.manualPairs.isEmpty {
                            Button("Clear Pins") {
                                store.manualPairs = []
                                store.isPicking3DLandmark = false
                                store.pendingManualPairIndex = nil
                            }
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.7))
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let status = store.localizeStatus {
                Text(status)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.82))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let res = store.localizationResult {
                Divider().background(.white.opacity(0.15))
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Solved 6-DoF Camera Pose")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.green)
                        Spacer()
                        Text("\(res.elapsedMs) ms")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    Text(String(format: "Pos:   %.6f°, %.6f°", res.solved.lat, res.solved.lon))
                        .font(.system(size: 10.5, design: .monospaced))
                    HStack(spacing: 8) {
                        Text(String(format: "Alt:   %.1f m WGS84", res.solved.altWgs84M))
                            .font(.system(size: 10.5, design: .monospaced))
                        if let fl = res.estimatedFloor {
                            Text("≈ Floor \(fl)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.orange, in: Capsule())
                        }
                    }
                    Text(String(
                        format: "Angle: Yaw %.1f° · Pitch %.1f° · Roll %.1f°",
                        res.solved.yawDeg, res.solved.pitchDeg, res.solved.rollDeg
                    ))
                    .font(.system(size: 10.5, design: .monospaced))
                    Text(String(format: "Lens:  vFOV %.1f° · RMSE %.2f px", res.solved.fovYDeg, res.solved.reprojRmsePx))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.cyan)

                    HStack(spacing: 6) {
                        Text("Overlay")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.75))
                        Slider(value: Binding(
                            get: { Double(store.queryPhotoOverlayAlpha) },
                            set: { store.queryPhotoOverlayAlpha = Float($0) }
                        ), in: 0...1)
                        Button("Exit") {
                            store.clearLocalizationOverlay()
                        }
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white, in: Capsule())
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(12)
        .frame(width: 295)
        .background(.ultraThinMaterial.opacity(0.95), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.white.opacity(0.16), lineWidth: 1)
        )
    }

    private func iconButton(
        systemName: String,
        active: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(active ? .cyan : .white.opacity(0.88))
                .frame(width: 24, height: 22)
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
                                .lineLimit(1)
                                .fixedSize()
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

            Text("F: Free-Fly (Street↔Sky) · G: 3DGS · L: Street Orbs · Drag: Look/Orbit · Scroll: Zoom/Glide · 1–4: Mode · H: h-Slice · Esc: Back")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.58))
                .lineLimit(1)
                .truncationMode(.tail)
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
