# Coast for Boosted

Coast is an independent iPhone and Apple Watch app for Boosted skateboards, for riders who lost the original app. It connects to the board over Bluetooth, works out which board you have, and shows charge, speed, odometer and a range estimate that learns from how you ride. There is no Coast account. Your ride log lives on your iPhone, and you can choose whether to save Watch workouts to Apple Health.

<p align="center">
  <img src="docs/screenshots/board.png" width="180" alt="Board screen for a Mini X at 82% with about 4.3 miles left">
  <img src="docs/screenshots/plan.png" width="180" alt="Plan for a trip to Washington Square Park: skate and take the L, 23 minutes, 60% charge on arrival">
  <img src="docs/screenshots/directions.png" width="180" alt="Directions for the first leg of the trip: skate to Bedford Av">
  <img src="docs/screenshots/ride-map.png" width="180" alt="Recorded ride on a map colored by energy use">
</p>

**Coast has only been ridden on a Mini X.** The other models use the same Bluetooth profile and are set up from Boosted's published specs, but nobody has confirmed them on real hardware yet. Start with the demo, and leave controls locked on your first connection.

You can build Coast for personal use and share the source for free under the [noncommercial terms](TERMS.md). Commercial use and sharing compiled apps need written permission.

## Supported boards

Coast reads the model from the board's controller and sets the wheels, ride modes and rated range from it.

| Model | Stock wheels | Modes | Top speed | Rated range |
| --- | ---: | ---: | ---: | ---: |
| Dual | 80 mm, 56T | 3 | 20 mph | 7 mi SR, 12 mi XR |
| Dual+ | 80 mm, 56T | 4 | 22 mph | 7 mi SR, 12 mi XR |
| Plus | 85 mm, 56T | 4 | 22 mph | 7 mi SR, 14 mi XR |
| Stealth | 85 mm, 56T | 5 | 24 mph | 7 mi SR, 14 mi XR |
| Mini S | 80 mm, 56T | 3 | 18 mph | 7 mi SR, 12 mi XR |
| Mini X | 80 mm, 56T | 3 | 20 mph | 14 mi |

Every board above can read its charge, speed, odometer, modes and lights. Changing the ride mode is limited to the Plus, Stealth and Mini X, the boards whose mode settings have been checked. On the others, Coast shows the mode but won't change it.

First-generation boards (2015) use a different Bluetooth profile and aren't supported. Neither is the Rev scooter. If a swapped or modified controller reports the wrong model, pick the real board in **Garage → Board**. That changes only what Coast assumes and how it draws the board. It never changes what Coast sends to the board.

## Put it on your iPhone

You need a Mac with Xcode 16 or later and an iPhone on iOS 17 or later. An Apple Watch on watchOS 10 or later is optional.

1. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) and clone this repository.
2. Choose your own identifiers. In `project.yml`, replace `org.example.coast` with a bundle ID you own, such as `com.yourname.coast`, and `group.org.example.coast` with a matching App Group. Change the same App Group in `Coast/WidgetSnapshot.swift` and `Coast/WatchComplication.swift`.
3. Run `xcodegen generate`, open `Coast.xcodeproj`, and under **Signing & Capabilities** choose your team for each target.
4. Connect your iPhone, choose the **Coast** scheme and your phone, and press **Run**. The Watch app, widgets and complications build with it.

For a device build, use a team that can provision App Groups and HealthKit. Register the App Group and enable it for each target that uses it.

To look around without a board, run it on a simulator and tap **Try the demo**.

## First connection

1. Park the board, switch off the remote, close other board apps and turn on Bluetooth.
2. Tap **Connect**. If the board is off, press its power button for two seconds and release. Then press the power button **five times quickly** until the light flashes blue.
3. Choose your board and tap **Pair** when iOS asks. The first connection only reads. It sends no settings.
4. Coast shows the model it found and sets stock wheels for it. In **Garage → Advanced → Readings**, check the model, firmware, mode count, charge and odometer against what you know about the board. Stop if anything looks wrong.

After that, Coast connects on its own when you open it, and disconnects about 30 seconds after you leave unless a ride is recording. It remembers your board by its Bluetooth identifier and never picks another board by name. Turn off **Connect automatically** in Garage to connect only when you tap. **Forget board** keeps recorded rides and clears the saved connection, charge, calibration, trip checks and learned pace for that board.

## What Coast does in 0.6.8 (build 21)

- **Board and range.** See live charge, speed and factory odometer readings. Compare estimated range with the rated range, or set a starting range for a ride mode in **Garage → Battery & range**. Coast learns from changes in charge and mileage even when you aren't recording a ride. It accounts for changes of mode, recent temperatures and the charge left in the pack.
- **Wheels and rides.** The trip meter uses your wheel setup. GPS calibration and Undo belong to the board you rode. Review recorded rides on a map colored by energy, speed, elevation or Watch heart rate, check Wh per mile and export a route as GPX.
- **Plan.** Compare skating, walking, transit and mixed trips. Check the estimated charge on arrival, hills, rain and street quality. In New York City, Coast plans its own subway and bus routes from bundled timetables, including transfers and the walk or skate to each stop.
- **Coast and Apple Maps.** Plan pairs Coast's quickest transit route with Apple Maps' transit estimate for the same departure. Compare arrival times, then follow Coast's steps or tap to open Apple Maps. If Coast has no route, you can still try Maps.
- **Directions.** Follow spoken turns and automatic rerouting, or open a leg in Apple Maps or Google Maps. You can resume a trip after Coast detects arrival. See which train or bus to board, how many stops to go and where to get off. With your own live relay, Coast refreshes times from the start of the trip through the last transit leg, even with the phone locked. It labels scheduled times and tells you when live data gets old.
- **Widgets and Apple Watch.** See charge and range on the Home and Lock Screens, follow a ride or trip in a Live Activity, and start or end rides from the Watch. During guidance, the Watch shows turns and taps your wrist. The Watch tells the iPhone whether a trip workout started. If it can't start, the iPhone reminds you to keep Coast open on the Watch for turns.
- **Workout settings.** In **Garage → Apple Watch**, **Track trips as Watch workouts** is on by default. Each trip keeps the choice you made at the start, even when you resume it. **Save rides to Health** controls saving separately.

<p align="center">
  <img src="docs/screenshots/watch-board.png" height="220" alt="Apple Watch showing board speed, charge, distance and heart rate">
  <img src="docs/screenshots/watch-ride.png" height="220" alt="Apple Watch ride screen with time, heart rate and an End button">
  <img src="docs/screenshots/widget-home.png" height="220" alt="Large Home Screen widget with charge, range, odometer and recent rides">
  <img src="docs/screenshots/widget-lock.png" height="220" alt="Lock Screen widgets showing charge and range">
</p>

## Your board's look

Coast shows a picture of your model from the top. Tap it to see the underside. To use your own board instead, go to **Garage → Name & dashboard → Use a photo of your board**. Shoot the top of the board from above on a plain floor. Coast cuts the board out of the photo when it can. The photo stays on your iPhone and isn't backed up.

## Wheels and distance

Coast assumes the stock wheels and pulley for your model. If you changed them, enter your wheel diameter and wheel pulley teeth in **Garage → Wheels**, and give the setup a name if you like. Distance, speed and range scale from there, assuming the stock motor pulley. Coast can't check that a wheel or pulley fits your board.

For better accuracy, calibrate against a measured ride of at least a mile, or accept the GPS suggestion after a clean ride. Range is an estimate. Don't use it as a safety instrument.

<p align="center">
  <img src="docs/screenshots/range-map.png" width="180" alt="Map of how far the board can reach on the current charge in Expert mode">
  <img src="docs/screenshots/battery-range.png" width="180" alt="Battery and range details: Coast's estimate, the rated range and what it learned from recent rides">
</p>

## Lights and ride modes

Tap **Beams** to switch the lights, or touch and hold it for brightness, startup and brake blink. Tap **Ride mode** to change modes. Both start with **Unlock**. Coast reconnects once and compares the controller with the details saved on the first connection. Controls open only when they match and the firmware is 2.7.0 through 2.7.2.

Each change needs your tap, fresh zero-speed readings, no charger and no ride in progress. A timeout, a gap in readings or a reconnection locks controls again. Check the lights and the remote after each change, because a readback can't prove a setting took effect.

Coast can't see battery health, individual cells or the remote's charge. It never updates firmware, resets faults, adds modes, or touches acceleration or braking.

## Plan data and optional services

The public build uses bundled NYC subway and bus timetables. **MapKit driving traffic estimates and corridor history are off.** The app still uses Apple Maps for route searches and transit estimates. **Live arrivals and timetable updates are off by default.** Both services are self-hosted. The relay and timetable host URLs ship empty, and you can configure either one independently.

### Live arrivals and alerts

Deploy [worker.js](Tools/Relay/worker.js) as a module Worker in your own Cloudflare account. Set a server-side secret named `BUS_KEY` with your MTA Bus Time key for live buses. Subway feeds and alerts work without that key. Configure a rate limiter named `LIMIT` on the Worker. Keep credentials out of the app and source tree.

In [project.yml](project.yml), set `CoastTransitRelay` under `targets → Coast → info → properties` to your Worker's HTTPS base URL. Omit the `/v1` suffix. Coast appends the paths for subway feeds, bus stops and alerts. Without a relay, Coast uses scheduled times.

### Timetable updates

To build fresh NYC schedules from MTA feeds, use Python 3.9 or later from the repository root. Choose separate cache and output folders outside the repository.

```sh
python3 -B Tools/Timetable/compile.py --cache ../coast-cache --out ../coast-timetable
```

Serve the output's `manifest.json` and `parts/` over HTTPS. Upload the parts first and publish the manifest last. Set `CoastTimetableURL` in the same properties section to the directory URL containing the manifest, without the filename. The app verifies each part before using it. Repeat the compile and upload as schedules change. To update the bundled copy instead, add `--bundle Coast/PlanData/Timetable` when compiling and rebuild the app.

After changing either URL, run `xcodegen generate` and rebuild Coast. To disable a service, clear its setting and regenerate. Bundled schedules have a limited service window. Plan warns when they need updating.

### Plan outside New York

[Tools/PlanData/build.py](Tools/PlanData/build.py) builds street and elevation data from NYC DOT bike routes, pavement ratings and USGS elevation. To change the region, adapt those sources and bounds, then run `python3 Tools/PlanData/build.py <cache-dir> Coast/PlanData`. Transit uses the separate [timetable compiler](Tools/Timetable/compile.py) and NYC-specific feeds, stops and service rules. Outside the US, replace the elevation and National Weather Service sources too.

## Privacy

- Coast uses location for planning, following a trip (including while the phone is locked) and GPS ride recording. A ride-start weather check can use a recent fix. Recorded routes and the temporary trip resume file are excluded from backup. You can turn off route saving or delete saved routes in Garage.
- Plan keeps up to 200 transit comparisons on this iPhone to show when Apple Maps is usually faster. Each comparison groups the start and end into areas about 150 meters across. This history is excluded from backups and cleared with **Delete all routes**.
- Directions and searches use Apple Maps. Before boarding, Coast can check Apple's transit time from your current location while Coast is on screen. Opening a leg in another maps app shares the selected route points with it. Weather requests send a location rounded to about half a mile to the National Weather Service. An optional relay receives feed names and bus stop numbers. A timetable host receives requests for the manifest and schedule files.
- During guidance the Watch receives your position and the route ahead in live messages. Coast leaves places out of the saved Watch context and complications. If enabled and authorized, the Watch saves workouts to Apple Health and shares ride heart rate with the iPhone for the ride map.
- Coast has no analytics or account service. You decide whether to run the optional transit services.

## Coast Check

[Coast Check](CoastCheck/CoastCheck.xcodeproj) is a separate, smaller app. It reads only the model, mode count and selected mode, then disconnects. Use it if you want to look before trusting Coast with a longer connection.

## Tests

Run unit and UI tests from the Coast scheme. The separate CoastCheck scheme has its own tests. `Tools/RadioReplay/run.sh <simulator UDID>` replays connection, ride and control scenarios against the app's Bluetooth code without a radio.

Coast is a community project with no affiliation with Boosted. Product names and pictures identify the hardware it's designed for.
