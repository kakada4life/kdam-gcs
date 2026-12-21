# Third-party notices

KDAM GCS's own source code is under the MIT License (see `LICENSE`). It talks to
other software and services, and its builds include other people's work:

## Flutter / Dart packages
Flutter (BSD-3-Clause), flutter_map (BSD-3-Clause), latlong2 (Apache-2.0),
geolocator (MIT), permission_handler (MIT), path_provider (BSD-3-Clause),
flutter_tts (MIT), ffi (BSD-3-Clause), media_kit (MIT) and their dependencies.
The full license text of every bundled package is shown in the app:
**menu > About KDAM GCS > View licenses**.

## Video playback (libmpv / FFmpeg)
The FPV video screen uses media_kit, whose Windows and Android builds bundle
**libmpv** and **FFmpeg**. These are licensed under the LGPL / GPL. Their source
code is available from https://github.com/media-kit/media-kit,
https://mpv.io and https://ffmpeg.org. On Linux the system libmpv is used.

## Map tiles
- Street map: © [OpenStreetMap](https://www.openstreetmap.org/copyright)
  contributors, ODbL. Tiles from tile.openstreetmap.org, used under the
  [OSMF tile usage policy](https://operations.osmfoundation.org/policies/tiles/)
  (no bulk downloading / offline scraping).
- Satellite: Esri World Imagery, © Esri, Maxar, Earthstar Geographics and the
  GIS User Community, used under [Esri's terms of use](https://www.esri.com/en-us/legal/terms/full-master-agreement).
  The tiles are fetched live by each user's app; none are included here.

## MAVLink / ArduPilot
The app speaks the MAVLink protocol (message definitions MIT-licensed,
https://mavlink.io). It contains no ArduPilot source code. "ArduPilot" is used
only to describe compatibility; this project is not affiliated with or endorsed
by the ArduPilot project.

## Logo
The KDAM GCS logo was made for this project with an AI image tool.
