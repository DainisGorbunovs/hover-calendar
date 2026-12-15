// swift-tools-version: 5.9
//
// Build with `just build` (see scripts/build-app.sh), which first builds
// `target/release/libhover_ffi.a` and generates the UniFFI Swift bindings into
// `Sources/hover_ffiFFI` and `Sources/HoverCalendarKit/Generated`.

import Foundation
import PackageDescription

let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let rustLib = repoRoot.appendingPathComponent("target/release/libhover_ffi.a").path

let package = Package(
    name: "MenuCalendar",
    platforms: [.macOS(.v13)],
    targets: [
        .systemLibrary(name: "hover_ffiFFI", path: "Sources/hover_ffiFFI"),
        .target(
            name: "HoverCalendarKit",
            dependencies: ["hover_ffiFFI"],
            path: "Sources/HoverCalendarKit",
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedLibrary("compression"),
                .unsafeFlags(["-Xlinker", "-force_load", "-Xlinker", rustLib]),
            ]
        ),
        .executableTarget(
            name: "MenuCalendar",
            dependencies: ["HoverCalendarKit"],
            path: "Sources/MenuCalendar",
            resources: [
                .copy("EarthTextures"),
                .copy("UKBankHolidays.json"),
                .copy("WeatherBoundaries.geojson"),
                .copy("GlobePlaces.json"),
            ]
        ),
        .executableTarget(
            name: "LookAround",
            dependencies: ["HoverCalendarKit"],
            path: "Sources/LookAround"
        ),
        .executableTarget(
            name: "Flyover3D",
            dependencies: ["HoverCalendarKit"],
            path: "Sources/Flyover3D"
        ),
        .testTarget(
            name: "MenuCalendarTests",
            dependencies: ["MenuCalendar", "HoverCalendarKit"],
            path: "Tests/MenuCalendarTests"
        ),
    ]
)
