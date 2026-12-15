# Apple 3D Maps / Flyover & 6-DoF Camera Localization Architecture

How this repo decodes Apple 3D Maps / Flyover (`style=52` `C3MM` 4D octrees, `style=15` `C3M\x03` v3.7 Edgebreaker + HEIC photogrammetry, `style=17` global WGS84 DSM, `style=33` Earth-at-Night), how it complements Look Around (`MCP4`), and the full engineering design for combining both into a **6-DoF single-image camera localization system** (estimating `lat`, `lon`, `altitude / floor`, `yaw`, `pitch`, `roll`, and `focal length` from arbitrary street, balcony, rooftop, or high-rise apartment photos).

Primary sources & implementation:

- Reverse-engineering notebook: `ios-15-6-1-apple-3d-maps-flyover-architecture` (`/Users/dainis/ghidra/projects/iOS/iOS.grsproj`).
- Pure-Rust decoders & live client: `crates/hover-core/src/lzma1.rs`, `crates/hover-core/src/flyover.rs`.
- CLI exporter: `crates/hover-tools/src/flyover.rs` (`just flyover`, `just flyover-regions`).
- UniFFI bridge: `crates/hover-ffi/src/lib.rs` (`FfiLiveFlyoverClient`).
- Native Metal 3D viewer: `Sources/Flyover3D/` (`just flyover-app`).
- Companion Look Around doc: `docs/munin-look-around.md`.

---

## 1. Apple Flyover 3D & The 4D `(z, x, y, h)` Octree

Standard web maps address tiles in 3 dimensions: `(z, x, y)` — zoom level, East–West column, and North–South row. Even in most 3D map engines, that tiling grid remains a 2D quadtree over the ground: every structure above a ground footprint is packed into a single `(z, x, y)` tile.

Apple Flyover adds a **4th tile-index coordinate, `h`** (vertical altitude slice), turning the tile pyramid into a **4D spatial octree `(z, x, y, h)`** paired with a metropolitan `region` ID:

- **Global discovery:** `gspe35-ssl.ls.apple.com/geo_manifest/dynamic/config` → `gspe21-ssl.ls.apple.com/xml/altitude-XXXX.xml` lists **1,431 Flyover 3D regions worldwide** (`Reg_z9_<x9>_<y9>` with `region_id = (1 << 23) | (x9 << 9) | y9`, plus legacy named cities such as `paris`, `Seattle`, `Yosemite`).
- **4D octree manifests (`style=52`, `C3MM` v2.1 / v2.2):** EOS-less `LZMA_ALONE` chunks carrying DFS-preorder 16-bit child occupancy bitmasks (`octant = ((h & 1) << 2) | ((y_tms & 1) << 1) | (x & 1)`) and WGS84 ellipsoidal elevation envelopes.
- **Photogrammetry tiles (`style=15`, `C3M\x03` v3.7):**
  - **Block 0:** Unit quaternion `q_xyzw` + WGS84 ECEF origin `t_ecef` mapping local right-handed **UEN** (`+X = Up, +Y = East, +Z = North`) to geocentric ECEF (`v_ecef = t_ecef + q * v_local * q^-1`).
  - **Block 1:** Embedded `512×512` bin-packed `HEIC` (`texFmt = 0x0d`) / `JPEG` (`0x00`) UV atlases (typically 2 per tile, 70%–91% of wire size).
  - **Block 2:** 10/11-stream Rossignac Edgebreaker connectivity (~2.1 bits/tri) + zero-header analytical inverse-quadratic Huffman (`weight[i] = 0xFFFFFFFF / (p3 + p2_cur * i)`) + dual-stack seam-aware 3D & UV parallelogram predictor.
- **Why `h` exists (horizontal skyscraper slicing):** Each tile has a fixed texture budget (`2 × 512×512` atlases, ~150 KB). Flat neighborhoods fit in `h=0`, while tall towers are sliced horizontally into stacked octree cubes at identical `(z, x, y)` so upper facades retain full texture density:
  - At `z=17` (~190 m footprint): Vauxhall / Nine Elms splits into `h=0` (`~0..100 m`) and `h=1` (`~100..200 m`).
  - At `z=19` (~48 m footprint): the Empire State Building splits across **5 stacked tiles** (`h=0, 4, 5, 6, 7`).
- **Unified WGS84 ellipsoidal datum:** `C3MM` altitude bounds, `C3M\x03` Block 0 origins, `style=17` global DSM (`minAlt + 0.25 * DN`), and Look Around `MCP4` `la_data` poses all share **WGS84 ellipsoidal height** — enabling centimeter-level alignment across neighboring tiles, stacked `h` slices, terrain, and street-level cameras.

### Quick CLI & App Commands

```bash
# Search all 1,431 worldwide Flyover regions
just flyover-regions paris

# Export stitched textured .obj + .mtl + 512x512 .png atlases + vertex-colored .ply
just flyover 51.48395 -0.12772 17 1

# Build and launch the native SwiftUI + Metal 3D explorer
just flyover-app
```

---

## 2. Flyover 3D vs. Look Around (`MCP4`) 3D

Both pipelines use Apple's custom Rossignac Edgebreaker + parallelogram prediction, but capture complementary halves of the physical world:

| Dimension | Flyover 3D (`C3M\x03`, `style=15`) | Look Around 3D (`MCP4` `CHNK` + `style=57`) |
|---|---|---|
| **Capture platform** | Aircraft oblique + nadir aerial photogrammetry | Street-level car / backpack LiDAR + 6-camera panoramic rig |
| **3D geometry** | Continuous city-scale building shells, roofs, bridges, skyscrapers (`z=13..20`, `h=0..7`) | Local per-stop depth shell (~5–100 m radius + sky dome) for click-to-walk & occlusion |
| **Visual resolution** | `2 × 512×512` HEIC UV atlases per tile (~10–30 cm/px; sharp from above, softer at street eye level) | `6 × ~2208×1872` HEIC cubemap faces per stop (readable signs, brick, storefronts; no roofs/skyline) |
| **Temporal axis** | Single city scan per region version | Multi-year repeat passes (e.g., 2019, 2020, 2024, 2026 at identical intersections) |
| **Coordinate frame** | Right-handed UEN → **WGS84 ECEF** | Camera-ray unprojection → **WGS84 ECEF** (~1 cm verified against `la_data`) |

Because both map into the exact same **WGS84 ECEF → local ENU** coordinate frame, they combine with zero scale drift and no Structure-from-Motion (SfM) alignment errors.

---

## 3. Combining Both for 6-DoF Single-Image Camera Localization

### The Problem: Locating an Arbitrary Photo (Including High-Rise Windows)

Given a single uncalibrated photograph — taken on a street, from a bridge, or out of a **25th-floor NYC apartment window** — estimate the full **6-DoF camera pose + intrinsics**:

$$\text{Pose} = (\text{lat},\ \text{lon},\ \text{alt}_{\text{WGS84}},\ \text{yaw},\ \text{pitch},\ \text{roll},\ f_{\text{focal}})$$

Street-level datasets (Look Around, Mapillary, OpenStreetView) fail on elevated apartment/balcony/rooftop views because every training image sits at `z ≈ 2 m`. **Flyover 3D solves this** because we hold the full metric 3D geometry of the city and a fast Metal GPU renderer capable of rendering views from *any* 3D coordinate in space.

### Two-Stage "Render-and-Match" Architecture

```text
Query Photo (phone / camera, unknown position, floor, angle, zoom)
   │
   ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ STAGE 1: Coarse 3D Global Search (Sim-to-Real Neural Retrieval)         │
│                                                                         │
│  • Offline Metal 3D camera sweep over target cities at multiple         │
│    altitudes (2 m, 15 m, 45 m, 90 m, 160 m) × 8 headings                │
│  • Plus spatially subsampled Look Around street views (multi-year)      │
│  • Frozen vision backbone (DINOv2 / SigLIP / MegaLoc) + lightweight     │
│    domain-bridging adapter trained on FREE pixel-aligned pairs:         │
│      (Real Look Around Photo  <-->  Metal Flyover Render @ same pose)   │
│  • Vector index (top-K coarse hypotheses within ~50–100 m & ~30°)       │
└─────────────────────────────────────────────────────────────────────────┘
   │  Top-K candidate 3D poses
   ▼
┌─────────────────────────────────────────────────────────────────────────┐
│ STAGE 2: Exact 6-DoF Pose Refinement (GPU World-XYZ + RANSAC PnP)       │
│                                                                         │
│  1. Render each top-K candidate in Metal with TWO attachments:          │
│       • Color (bgra8Unorm)        — textured 3D Flyover city view       │
│       • World-XYZ (rgba32Float)   — exact ENU (E, N, U) per pixel       │
│  2. Run dense 2D-to-2D local feature matching (RoMa / LightGlue)        │
│     between Query Photo and rendered Flyover view                       │
│  3. Lift 2D matches to exact 2D-to-3D correspondences via World-XYZ:    │
│       (u_query, v_query)  <-->  (E, N, U)                               │
│  4. Solve 6-DoF pose + focal length via pure-Rust RANSAC P3P/P4Pf       │
│     + Levenberg-Marquardt reprojection refinement                       │
│  5. Re-render Metal view from solved pose & run 1 refinement pass       │
└─────────────────────────────────────────────────────────────────────────┘
   │
   ▼
Output: (lat, lon, altitude_m / estimated floor, yaw, pitch, roll, focal_mm)
      + inlier confidence score
      + live semi-transparent photo overlay inside Flyover 3D.app
```

---

## 4. Why This Design Works So Well

### 4.1 Free Sim-to-Real Training Supervision
Real photographs differ in sharpness, dynamic range, weather, and exposure from Flyover's `512×512` photogrammetry textures. Normally bridging this sim-to-real gap requires expensive manual labeling. Here, **we get unlimited pixel-aligned ground-truth pairs for free**:

- Every Look Around stop gives a real high-resolution street image with exact `(E, N, U, yaw, pitch, roll, fov)`.
- Rendering the Flyover 3D city from that *exact same camera pose* in Metal produces the matching synthetic view.
- Multi-year Look Around stops (e.g., 2019 vs. 2026) add cross-season / cross-weather positive pairs at the same coordinates.
- Contrastive fine-tuning (InfoNCE / triplet loss) on a small projection/LoRA adapter maps `(Real Photo 2019, Real Photo 2026, Synthetic Metal Flyover Render)` from the same pose to the same embedding vector, while pushing different poses apart. Because architectural geometry generalizes vertically, the learned sim-to-real invariance transfers immediately to elevated high-rise windows.

### 4.2 Exact 3D Coordinate G-Buffer in Metal
Our existing `FlyoverMetalRenderer` (`Sources/Flyover3D/FlyoverMetalRenderer.swift`) already transforms every vertex into unified local ENU meters. Adding a second `rgba32Float` render attachment that writes `float4(in.worldPos, 1.0)` gives **sub-centimeter 3D coordinates for every visible building pixel at virtually zero extra cost** — eliminating the need for slow ray-triangle intersection during matching.

### 4.3 Optional 3D Skyline Profile Signal
For any `(lat, lon, alt)`, we can also render a lightweight `360° × 1` (or `360° × 64`) horizon-elevation / depth silhouette directly from the `C3M\x03` triangles. That compact 1D vector encodes the exact building roofline silhouette around the camera — useful both as a fast geometric filter and as an auxiliary training target for a geo-localization network.

---

## 5. Additional Synergies Enabled by the Same Data

1. **Unified "Sky-to-Street" Mode in `Flyover 3D.app`:**
   - Stream `style=57` Look Around stops along the 3D roads inside Flyover, render capture nodes draped onto the 3D streets, and swoop smoothly from aerial 3D into street-level `2208×1872` panoramas.
   - Optionally project nearby Look Around cubemap faces onto lower Flyover building walls in Metal (projective texturing gated by depth/normal checks) for crisp street-level signage on true 3D city meshes.
2. **Aligned 3D Gaussian Splatting (3DGS) / COLMAP Exporter:**
   - Export Flyover `C3M` vertices as `points3D.ply` (metric building shells + rooftops) alongside Look Around rectified pinhole views + `MCP4` depth maps as `cameras.txt` / `images.txt` / `transforms.json` in the same ENU frame — giving `gsplat` / `nerfstudio` / `Brush` a drift-free, metric street-to-skyline initialization.

---

## 6. Apple Silicon (M1 Max) & SSD-Wear Budget

Designed specifically to keep **internal SSD wear minimal** and stay comfortably inside **32 GB unified memory**:

| Resource | Naive Raw Export (Avoid) | Optimized Streaming Pipeline |
|---|---|---|
| **Look Around imagery** | Raw `6 × 2208×1872` HEIC (~2 MB/stop), every 4 m → hundreds of GB / TB | Fetch **LOD 4** (~512–640 px) or rectify `384×384` JPEGs in RAM (~25 KB/view), spatially subsampled every **15–25 m** |
| **Synthetic Flyover bank** | Saving millions of uncompressed PNGs to disk | Render `512×512` offscreen in Metal → extract **fp16 768-D embeddings directly in RAM** (~1.5 KB/view) → write once sequentially |
| **Example 10-city index** | > 500 GB raw | 50k–100k poses × 4–8 views = **~1–3 GB** embedding index + **~3–8 GB** compact training shards |
| **Write pattern** | Millions of tiny random files (high SSD write amplification) | Append-only sequential **SQLite / tar shards** (write-once, minimal WAF) |
| **CDN politeness** | Unthrottled scraping | Bounded concurrency (≤ 8–16), local write-once tile cache, focused research bboxes |

On an M1 Max (32-core GPU, 400 GB/s memory bandwidth):
- Metal synthetic view rendering: **~200–500 views/sec** at `512×512`.
- Pretrained vision backbone (DINOv2-base / SigLIP) adapter fine-tuning: **minutes to ~1–2 hours** for a multi-city dataset.
- Single-image query localization (Stage 1 lookup + top-5 Stage 2 Metal World-XYZ renders + matching + RANSAC PnP): **~0.5–2 seconds end-to-end**.

---

## 7. ML Runtime Options (Respecting Crate & Security Policy)

Before adding any ML runtime, new crates/libraries must be explicitly vetted. Three clean paths fit this repo's architecture:

1. **Apple CoreML (`Vision` / `CoreML` system frameworks, zero new Rust crates):**
   - Run converted CoreML `.mlpackage` models (DINOv2 / SigLIP + LightGlue/SuperPoint) natively on the Apple Silicon Neural Engine (ANE) & GPU directly from Swift inside `Flyover 3D.app`.
   - Zero third-party runtime binaries; pure macOS system frameworks.
2. **Pure Rust (`candle` or `burn` with Metal backend — requires crate vetting):**
   - Keeps both dataset export, training/adapter fine-tuning, embedding index, and RANSAC PnP inside the Rust workspace with zero Python.
3. **Apple MLX (Swift `mlx-swift` — requires dependency vetting):**
   - Fastest local fine-tuning ergonomics on M1 Max unified memory for LoRA / contrastive adapter training, while exporting inference weights to CoreML or safetensors.

---

## 8. Strengths, Limitations & Responsible Use

### Expected Accuracy
- **Best case** (daytime view showing multiple distinct buildings, skyline, or street intersection within a Flyover region such as NYC, London, SF, Paris, or Tokyo):
  - Position: **~1–5 m horizontal**, **~2–6 m vertical** (~1–2 floors).
  - Orientation: **~0.5°–1.5°** on yaw, pitch, and roll.
- **Challenging / failure cases:**
  - Heavily occluded frames (mostly indoor wall/curtains with only a tiny sliver of one featureless facade).
  - Extreme nighttime or heavy fog (minimal visible building structure).
  - Brand-new construction erected after Apple's latest Flyover scan, or regions outside the 1,431 Flyover footprints.
  - Ultra-narrow telephoto shots of a single repetitive glass curtain wall lacking unique landmarks.

### Responsible Use
High-accuracy 6-DoF visual positioning (especially resolving floor/window elevation) is powerful for personal photo cataloging, architecture/film analysis, AR/VPS research, and verifying public landmarks — and carries obvious privacy risks if misused against private individuals. Keep datasets and tooling scoped to consented, personal, or public-landmark research workflows.

---

## 9. Suggested Implementation Roadmap

1. **Metal G-Buffer & Virtual Camera Rig (`Sources/Flyover3D/`):**
   - Add an `rgba32Float` World-XYZ render target alongside color in `FlyoverMetalRenderer.swift`.
   - Add a headless `--export-sim2real <city> <out_dir>` mode generating paired `(Look Around real view, Metal Flyover render, World-XYZ, exact pose JSON)` for a pilot neighborhood (e.g., Midtown Manhattan or Central London).
2. **Pure-Rust 6-DoF Pose Solver (`crates/hover-core/src/pnp.rs`):**
   - Zero-dependency RANSAC P3P / EPnP + Gauss-Newton / LM refinement solving `(R, t, focal)` from 2D–3D matches, with unit tests on synthetic projections from real `C3M\x03` meshes.
3. **Coarse Index + Dense Matcher Integration:**
   - Pick vetted runtime (CoreML / Rust `candle` / MLX), build the multi-altitude city embedding index, and wire Stage 1 → Stage 2 into a "Locate Photo…" sheet inside `Flyover 3D.app` with an interactive opacity overlay slider to inspect solved camera alignment live in 3D.
