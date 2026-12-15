# Menu Calendar

Hover over the built-in macOS menu-bar date and time to see the calendar, daylight globe, and six world clocks together. The calendar stays open as you move into it, so you can browse with the arrows or return with **Today**. Click the month heading to jump directly to another month or type a year. Bring two fingers together over the calendar to step from dates to months to years. Spread your fingers to go back one level. Click a date to keep its details in the footer. The grid highlights today, shades weekend columns, and marks public holidays with a teal dot. Hover over a date for a raised highlight and its date or holiday name. The calendar shows the next holiday in the month when available. Week numbers, the first day of the week, and weekends follow your Mac’s calendar and regional settings.

The world-clock strip shows London, New York, Chicago, San Francisco, Riga, and Taipei. The clocks run from earliest to latest local date and time and refresh each minute and show 24-hour local time and UTC offsets, with time-zone abbreviations where available. A city’s date appears when it differs from yours. Pause over a city in the strip to fly to it. Long flights pull back for the turn and then zoom in on arrival. The daylight strip shows local sunrise, sunset, and the city’s position in its day. Clicking a city focuses it immediately.

The globe updates its solar lighting every minute. It renders terrain, ocean reflections, cloud shadows, twilight, and city lights. The cloud layer uses a [NASA satellite composite](https://science.nasa.gov/earth/earth-observatory/the-blue-marble-true-color-global-imagery-at-1km-resolution/) with lighting calculated for the current time. It works offline with satellite composites from [NASA Blue Marble Next Generation](https://science.nasa.gov/earth/earth-observatory/blue-marble-next-generation/base-topography/) and [NASA Black Marble](https://science.nasa.gov/earth/earth-observatory/earth-at-night/maps/). The Sun’s position is calculated using [U.S. Naval Observatory solar coordinates](https://aa.usno.navy.mil/faq/sun_approx) and [sidereal time](https://aa.usno.navy.mil/faq/GAST).

Imagery credits go to NASA Earth Observatory and Reto Stöckli (Blue Marble) and to Joshua Stevens using Suomi NPP VIIRS data from Miguel Román, NASA GSFC (Black Marble).

The opening view centers on the city matching your Mac’s time zone when one is available. Choose **… → Use My Location…** and grant macOS location access to center on your actual area and show its daylight times. The app keeps the latest fix in memory while running.

Choose **US**, **E&W**, **SCO**, or **NI** in the calendar footer to change which holidays you see. The default follows the Mac’s region for the United States and United Kingdom. The U.S. calendar includes nationwide federal holidays and their observed weekdays. The UK schedules include officially published substitute days and currently cover 2019–2028. [U.S. Office of Personnel Management](https://www.opm.gov/policy-data-oversight/pay-leave/federal-holidays/) · [GOV.UK bank holidays](https://www.gov.uk/bank-holidays)

## Build and run

Use macOS 13 or later with Xcode or the Swift command-line tools, plus a Rust toolchain (`cargo`) for the UniFFI core (`crates/hover-core`, `crates/hover-ffi`) and asset tooling (`crates/hover-tools`).

With `just` installed, run `just build` to build the app or `just run` to build and launch it. You can also use the build script directly.

```sh
./scripts/build-app.sh
open ".build/Menu Calendar.app"
```

Hover over the built-in date and time or the space directly above it. Clicking the clock still opens Notification Center. Click **…** over the globe and choose **Quit Menu Calendar** to exit.

## Apple Weather layers

The popup opens on the 3D daylight globe. Use the thermometer, wind or rain button at its upper left to switch overlays. Click the selected button again to clear it. Sunrise, sunset, the daylight strip and the day/night boundary stay visible as you orbit, zoom or select a city. Hatching on the globe marks locations outside the available weather field. The optional **… → Show Regional Map** opens the labeled MapKit detail view. Choose **Show 3D Globe** to return.

A build signed for WeatherKit fetches Apple forecasts directly for the camera footprint, including cities outside the user’s saved locations. The city reading and the five-by-five regional forecast grid load independently. The grid follows a settled camera, reuses hourly forecasts across layers, and limits concurrent requests. Wind trails follow the interpolated east and north components. With Reduce Motion enabled, the trails hold still. Forecast precipitation is expressed in mm/h.

The ad-hoc build can display temperature, wind and radar tiles already present in Apple Weather’s local map cache. These appear as **Cached** on the globe, with the frame time. This preview has no independent authorization to download new tiles from Apple’s Weather map server. In the regional view a saved city’s point forecast can supply the pin reading when the map is unavailable. A point reading supplies no regional coverage.

Temperature freshness uses the HTTP response date because Weather refreshes tile bodies in place. Wind and radar use their URL frame times. Where several zoom levels cover the same frame, the most detailed valid sample wins. Clear radar returns remain distinct from missing data. Both the globe and the regional map draw bundled Natural Earth coastlines and national land borders. [Natural Earth map data](https://www.naturalearthdata.com/)

**WeatherKit builds.** Set `WEATHERKIT_PROFILE` to a macOS provisioning profile for an explicit App ID with WeatherKit enabled, and `CODE_SIGN_IDENTITY` to its signing identity. Run `just run` to build and launch `.build/Menu Calendar Weather.app`. [Apple WeatherKit setup](https://developer.apple.com/help/account/services/weatherkit/)

Temperature, precipitation forecast and radar colours come from Weather’s cached scale metadata. The wind colours use the thirteen WeatherMaps Beaufort stops across 0–70 m/s. Run `just colour-scales` to inspect Weather’s cached scale metadata, `just boundaries` to regenerate the bundled Natural Earth 1:50m linework, and `just satellite` to rebuild the bundled satellite imagery texture via the native Rust `hover-tools` CLI. The same CLI also fetches Apple Maps Look Around street-view cubemaps for offline use (`just munin-list <lat> <lon>` to browse capture stops, `just munin-near`, `just munin-pano`, `just munin-all`, or `just munin` to export); see [docs/munin-look-around.md](docs/munin-look-around.md).

`just preview` runs the standalone Metal globe rendering checks and writes images under `.build/globe-previews`. The previews exercise the same Metal renderer used by the popup.

## Trackpad gestures

Over the calendar, swipe horizontally with two fingers to pull the next or previous month into view. The page snaps into place when you commit the swipe.

Over the globe, drag or use two fingers to orbit the Earth, then release to let it coast. Pinch over the globe to zoom into the spot beneath the pointer. The popup temporarily takes app focus while the pointer is over the calendar or globe and returns it when you move away. A double-click zooms into that spot too. Globe zoom goes up to 1024× across daylight and weather layers (streaming and caching live Apple Maps satellite tiles past 5× while fading out the static cloud shell). Hover over the city control to open the picker, then pause on a name for a closer look, or click it to focus immediately. Choose **Reset Globe** in the options menu to return to the opening view. Pinch together to pull back for the full Earth.

Supported Force Touch trackpads give a small tap when a month or city selection commits and when zoom snaps to its limits.

## Clock position

The app uses pointer coordinates and the menu bar’s bounds. It requires no Accessibility or Screen Recording permission. The default hover area is 145 points wide and ends 20 points from the right edge, matching the tested macOS 27 clock layout. If your clock format or menu bar layout changes, set the width and right inset in points, then relaunch the app.

```sh
defaults write local.menucalendar.app ClockHoverWidth -float 145
defaults write local.menucalendar.app ClockHoverRightInset -float 20
```

The build script signs the app locally. Set `CODE_SIGN_IDENTITY` when building if you have a signing identity you want to reuse.
