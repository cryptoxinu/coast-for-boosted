# Coast for Boosted

Coast is an independent iPhone and Apple Watch app for Boosted skateboards, for riders who lost the original app. It connects to the board over Bluetooth, works out which board you have, and shows charge, speed, odometer and a range estimate that learns from how you ride. There is no account, and your rides stay on your phone.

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

A free Apple Account works, but Apple's free provisioning expires after 7 days, so you'll need to run it from Xcode again each week. A paid Apple Developer Program membership lasts a year and adds beta distribution to your other devices.

To look around without a board, run it on a simulator and tap **Try the demo**.

## First connection

1. Park the board, switch off the remote, close other board apps and turn on Bluetooth.
2. Tap **Connect**. If the board is off, press its power button for two seconds and release. Then press the power button **five times quickly** until the light flashes blue.
3. Choose your board and tap **Pair** when iOS asks. The first connection only reads. It sends no settings.
4. Coast shows the model it found and sets stock wheels for it. In **Garage → Advanced → Readings**, check the model, firmware, mode count, charge and odometer against what you know about the board. Stop if anything looks wrong.

After that, Coast connects on its own when you open it, and disconnects about 30 seconds after you leave unless a ride is recording. It remembers your board by its Bluetooth identifier and never picks another board by name. Turn off **Connect automatically** in Garage to connect only when you tap. **Forget board** removes the shortcut and keeps your rides.

## What Coast does

- **Board.** Live charge, speed and odometer, with Coast's range next to the board's rated range. While the board is away, it shows the last reading.
- **Range that learns.** Coast starts from the model's rated range and learns from your riding. It doesn't need **Start ride** or GPS for this: it uses the charge and odometer readings it takes whenever the board is connected.
- **Rides.** Each recorded ride gets a map colored by energy, speed, elevation or Apple Watch heart rate, plus charts and Wh per mile. Export a route as GPX.
- **Plan (New York City).** Compares skating, subway, bus and mixed trips against your charge, scores the road quality of each route, warns about rain, and can walk you through a trip step by step.
- **Widgets, Live Activity and Apple Watch.** Charge and range on the Home and Lock Screen. A recording ride shows on the Lock Screen and in the Dynamic Island. Start or end a ride from the Watch.

## Your board's look

Coast shows a picture of your model from the top. Tap it to see the underside. To use your own board instead, go to **Garage → Name & dashboard → Use a photo of your board**. Shoot the top of the board from above on a plain floor. Coast cuts the board out of the photo when it can. The photo stays on your iPhone and isn't backed up.

## Wheels and distance

Coast assumes the stock wheels and pulley for your model. If you changed them, enter your wheel diameter and wheel pulley teeth in **Garage → Wheels**, and give the setup a name if you like. Distance, speed and range scale from there, assuming the stock motor pulley. Coast can't check that a wheel or pulley fits your board.

For better accuracy, calibrate against a measured ride of at least a mile, or accept the GPS suggestion after a clean ride. Range is an estimate. Don't use it as a safety instrument.

## Lights and ride modes

Tap **Beams** to switch the lights, or touch and hold it for brightness, startup and brake blink. Tap **Ride mode** to change modes. Both start with **Unlock**. Coast reconnects once and compares the controller with the details saved on the first connection. Controls open only when they match and the firmware is 2.7.0 through 2.7.2.

Each change needs your tap, fresh zero-speed readings, no charger and no ride in progress. A timeout, a gap in readings or a reconnection locks controls again. Check the lights and the remote after each change, because a readback can't prove a setting took effect.

Coast can't see battery health, individual cells or the remote's charge. It never updates firmware, resets faults, adds modes, or touches acceleration or braking.

## Plan outside New York

Plan ships with New York City data: NYC DOT bike routes and pavement ratings, MTA subway and bus schedules, and USGS elevation. Weather comes from the US National Weather Service. Everything else in Coast works anywhere.

To adapt Plan to another city, edit `Tools/PlanData/build.py`:

- **Bike lanes and pavement:** point the sources at your city's open data. Pavement ratings are optional.
- **Transit:** use your agency's GTFS schedule.
- **Elevation:** change the bounding box. The USGS source covers the US only.
- **Map:** change the map's starting region in `Coast/PlanModel.swift`.

Then run `python3 Tools/PlanData/build.py <cache-dir> Coast/PlanData`. Outside the US you'll also need another elevation source and another forecast source in `Coast/PlanWeather.swift`.

### Live train and bus times (optional)

Without setup, Plan uses scheduled times. For live New York times, deploy your own relay to a free Cloudflare account. The full steps are in [Tools/Relay/README.md](Tools/Relay/README.md). In short, from the `Tools/Relay` folder:

1. Run `npx wrangler login`.
2. For live buses, get a free MTA Bus Time key and run `npx wrangler secret put BUS_KEY`.
3. Run `./refresh.sh` (Node 22.19 or newer).
4. Put the address it prints in `CoastTransitRelay` in `project.yml`, run `xcodegen generate`, and build again.

The MTA's terms don't let an app read its feeds directly, which is why the relay exists. Run `./refresh.sh` weekly to keep the schedules current. The app picks up new ones within a day.

## Privacy

- Location is used while a ride with **GPS speed** is recording, and while you plan or follow a trip. When a ride starts, Coast checks for rain only if a recent location fix already exists. Routes are saved only on your iPhone, excluded from backup, and can be deleted.
- Plan uses Apple Maps for directions and sends a location rounded to about half a mile to the National Weather Service. Your relay, if you set one up, receives feed names and bus stop numbers, never your location.
- Heart rate comes from the Watch workout and stays on your iPhone, excluded from backup.
- There is no account, analytics or server of ours. Widgets and the Watch get summaries without board identifiers.

## Coast Check

[Coast Check](CoastCheck/CoastCheck.xcodeproj) is a separate, smaller app. It reads only the model, mode count and selected mode, then disconnects. Use it if you want to look before trusting Coast with a longer connection.

## Tests

Unit and UI tests run from the Coast scheme. `Tools/RadioReplay/run.sh <simulator UDID>` replays connection, ride and control scenarios against the app's Bluetooth code without a radio.

Coast is a community project with no affiliation with Boosted. Product names and pictures identify the hardware it's designed for.
