# Earth Rally

A standalone BeamNG.drive HUD mod for timed BeamNG.Earth stages. It does not modify the Earth mod or its server.

## Install

1. Copy the `earth_rally` folder into your BeamNG.drive user folder's `current\mods\unpacked` folder. Its `lua`,
   `scripts`, `ui`, and `art` folders must be directly inside `earth_rally`.
2. Restart BeamNG.drive. Launch BeamNG.Earth normally, enter its Freeroam level, and wait for the ground to load.
3. Use the game's UI Apps editor to add **Earth Rally** to your layout.

For distribution, zip the *contents* of `earth_rally` (not the containing folder) and put the zip in `current\mods`
instead. Install either the zip or the unpacked copy, not both. The mod needs BeamNG.Earth API 1.7 or newer.

## Drive

Choose a stage, press **Teleport**, and wait for the GPS route. The map shows routing errors. Once the GPS route
arrives, the car is automatically aligned onto the road facing the stage direction. Stop near the start and press
**Start**. You can also select **Current GPS Route** from the stage dropdown to race any route plotted on the in-game
BeamNG.Earth map on the fly without teleporting (checkpoints are generated automatically along the route, and ad-hoc
runs are not saved to `earthRally-scores.json`). The car is held during the three-second countdown.
A red 30 m radius ring marks the start point after teleporting and during the countdown; it disappears at Go.
It is a visual marker only: starting is allowed within 60 m of its centre. The ring follows terrain height, so it
may not lie on an elevated bridge.
The timer starts at Go and stops when the final checkpoint is entered. Checkpoints must be visited in order.
The timer and countdown pause with the simulation. **Cancel** releases the hold and cancels a run.

The app saves one local personal best per stage in `settings\earthRally-scores.json` in the BeamNG user folder.
The timer includes penalties. At each checkpoint it shows the cumulative time difference against the corresponding
checkpoint of the best completed run at the start of this attempt. A first run has no comparison. Editing a stage's
name, coordinates, checkpoint order or radii gives it a separate record. CA1 has only a finish, so it has no
intermediate split.

**GPS route ready** means the route was planned, not that its world is cached. To download ahead automatically,
set BeamNG.Earth's **Settings > Storage > Download along the GPS route** to the whole route (up to 300 miles).
The Earth map shows download progress while it is active.

For a saved, pinned cache, use **Pre-cache route** on the Earth map's GPS box after planning. Select **Build the
world too** to prebuild supported world content, and check the Places panel for progress and warnings, including
unavailable items. Some sources may be excluded and fetched while driving. The world still streams around the
vehicle; neither this nor the local start-area readiness guarantees that the entire route is loaded in-game.

Crashes and driving off route do not themselves stop the timer. A suspicious position jump adds 30 seconds; it does
not count any checkpoints crossed during the jump. If the car lands inside the next checkpoint, leave it and enter
again to register it. The game cannot reliably distinguish a reset from a tracking glitch, so either can incur this
penalty. Teleporting, changing vehicles, losing the Earth connection, or destroying the vehicle cancels the run.
This is not cheat-proof: only the ordered checkpoints are enforced. A release error is displayed; press **Cancel**
to retry. The hold uses BeamNG's vehicle freeze action; its behavior with other mods that also freeze the same vehicle
has not been verified.

### Race AI rivals

Open **AI Menu** and increase **Rivals** above `0` (`1–5`; `0` is normal Time Trial mode), then press **Start** after
the route is ready. Rivals spawn single-file ahead of you on the route (matching your car's PI class by default, or
mirroring your car / a chosen class). All cars are held during the countdown and released at Go. Your timer,
checkpoints, penalties and personal best work identically to Time Trial; rivals are not scored.
The HUD shows your race position and gaps (or the single rival's distance ahead/behind and checkpoint delta), plus
finish standings.

Rivals are driven by BeamNG's stock AI (`ai.driveUsingPath` with `ai.setRacing(true)` enabled by default), routed along
Earth's streamed road graph using `map.getPath` up to 450 m ahead (with connected edge-walking and route sampling as
fallbacks). A curvature-based exit speed on the tail waypoint prevents dead-end braking at the edge of the clipped
graph, and `onVehicleMapmgrUpdate` plus a 1 s heartbeat re-sends the forward-trimmed path whenever Earth reloads the
streamed graph. Ground exists only in a block around the player, so rivals combine lead-distance caps with
`groundHeight` (`'terrain'` vs `'land'`) safety checks: they taper speed past 300 m ahead, hold past 400 m (or within
90 m of the block's forward edge) until back under 380 m with 120 m of terrain ahead, and respawn 30 m behind you if
they leave the back edge (or fall more than 350 m behind), with skipped checkpoints counted as passed. **AI Menu**
exposes rival count (`0–5`), opponent class/mode, **Watch AI**, aggression (`0.3–2.0`, default `1.0`), **Avoid cars**,
**Racing line**, and **AI skill params** / **AI Lab**. Rivals are removed when the race ends or is
cancelled, and when the run is cancelled by a teleport, vehicle change or disconnect. In-game testing has been run on
Angeles Crest and CA1; rebases and some edge cases remain mock-tested only.

## Create stages

Edit [stages.json](art/earthRally/stages.json) in the installed mod, then reload the extension (`earthRally_main.reload()` or restart). Keep a backup of
your edits when replacing the mod. The bundled Baltimore route is a short test route, not a real rally stage.

Each stage has a `name`, a `start` (`lat` and `lon` in decimal degrees), and a `checkpoints` array in driving order.
The final checkpoint is the finish. Each checkpoint accepts an optional `name` and `radius` in metres (default 20,
allowed 5–200). A stage must have 1–11 checkpoints in total. The GPS plans from the car's current position through
these points; it can reroute, so checkpoints enforce their order but do not prevent every possible shortcut.
Place intermediate checkpoints more than 40 m from the start and from each other where practical: Earth's GPS
considers a waypoint reached within 40 m. It may also stop guiding shortly before the finish.

The stage checks horizontal distance, not altitude; avoid placing checkpoints where another road crosses directly
above or below. Checkpoint circles are not drawn in the world. The GPS routes on mapped roads and may fail if points
are off-road, unreachable or the routing service is unavailable. The UI will wait for a valid route with all
waypoints still ahead; check the Earth map and teleport again to retry if the route was changed or a waypoint was
already passed.

To find coordinates, right-click a location on the Earth world map and choose **Copy coordinates**, or use
[OpenStreetMap](https://www.openstreetmap.org/) and right-click **Show address**. Use latitude first, longitude
second. Verify the location and direction in-game before a timed run.

### Import a GeoJSON route

With Python installed, run from the repository root, substituting your file, stage name and checkpoint count:

```powershell
python addons\earth_rally\geojson_to_stage.py "C:\path\route.geojson" --name "My stage" --checkpoints 4
```

The command prints one stage object; add it to the `stages` array in the installed `stages.json`, then reload the
extension. It does not modify existing files. The input must be a GeoJSON LineString, a Feature containing
one, or a FeatureCollection containing exactly one such Feature. Start and finish come from its first and last
coordinates. `--checkpoints` is the number of intermediate checkpoints (0-10, default 4); the finish is separate.
Intermediate points are spaced approximately evenly along the input line. The GPS plans its own route between
them, which may differ from the original line; check it on the map before driving.

## Tests

Run `luajit addons/earth_rally/tests/test_rally.lua`, `luajit addons/earth_rally/tests/test_startzone.lua`,
`luajit addons/earth_rally/tests/test_scores.lua`, `luajit addons/earth_rally/tests/test_rival.lua` and
`node addons/earth_rally/tests/test_ui.mjs`. For the import helper run
`python -m unittest discover -s addons\earth_rally\tests -p test_geojson_to_stage.py`.
`luajit addons/earth_rally/tests/sim_driver.lua` simulates the Custom AI controller on a simplified vehicle model and
prints off-line distance, collision and rebase measurements. It has no pass/fail result.
In-game testing is still needed for the HUD,
vehicle freeze and teleport behavior.
