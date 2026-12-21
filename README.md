# KDAM GCS

An open-source ground control station for **ArduPilot** drones (best tested on
ArduCopter), written in Flutter. It runs on **Android, Linux and Windows**.

![logo](assets/logo.png)

## Features
- **Flight screen:** full-screen satellite/street map, attitude indicator with
  compass, battery/GPS/link status, slide-to-confirm Arm / Takeoff / Land / RTL,
  flight mode picker, FC messages, and voice callouts.
- **Mission planner:** tap to add waypoints, drag to move them, set altitude
  per waypoint, takeoff altitude and end action (RTL/LAND/hover), distance and
  time estimate, and upload/download.
- **Vehicle setup:** frame, accelerometer / compass calibration (with a
  coverage map), radio calibration, sensors, serial ports, flight modes,
  failsafes, motor test, full parameter list, and parameter backup/restore
  (Mission Planner `.param` files).
- **Vibration & EKF health**, pre-arm checks, geofence, logs, FPV video.

## Connecting
On desktop the app scans USB serial ports by itself. Network links are only
opened when you pick them under **Connection** on the start card. On Android
it listens on WiFi automatically.

| Link | How |
|---|---|
| USB (auto) | Flight controller or telemetry radio by USB (Linux `/dev/ttyACM*`, `/dev/ttyUSB*`; Windows `COMn`) at 115200 / 57600 baud. Bluetooth COM ports are skipped in auto mode but can be picked by hand. |
| Bluetooth serial | FCs with built-in Bluetooth or HC-05/HC-06 modules (Classic SPP). Pair it in the system Bluetooth settings first, then pick it under Connection > Serial port. On Windows it shows up as a COM port. On Linux the app connects straight to the paired device, so no `rfcomm bind` or root is needed. |
| WiFi / UDP | Any MAVLink WiFi bridge on UDP, e.g. an ESP32 bridge (default address 192.168.4.1, app listens on 14550, sends to 14555) |
| TCP | Connects out to a MAVLink TCP server, e.g. SITL `tcp:5760` |

### Windows firewall prompt
The first time you choose **WiFi / UDP**, Windows Defender Firewall asks
whether KDAM GCS may use the network. The app has to listen on a UDP port
(14550) so the drone's WiFi bridge can send it telemetry.
**Allow Private networks only** (your home or drone WiFi) and leave Public
unticked. USB and TCP links don't trigger the prompt, and the app opens no
network listener at startup. If you clicked Cancel by mistake, allow
`kdam_gcs.exe` again in *Windows Security > Firewall & network protection >
Allow an app through firewall*.

## Download
Ready-made builds are on the [Releases](../../releases) page:
- **Windows:** `KDAM_GCS_Setup.exe` is the installer (no admin rights
  needed). It adds KDAM GCS to the Start menu so Windows search finds it, and
  you can remove it under *Settings > Apps*.
  `kdam_gcs-windows.zip` is the portable version: **extract the whole zip
  first** (right-click > Extract All), then run `kdam_gcs.exe` from the
  extracted folder. Running it from inside the zip does not work, because
  Windows only unpacks the .exe and not the DLLs next to it. On first run the
  app offers to install itself into the Start menu.
- **Linux:** `kdam_gcs-linux.tar.gz`: extract and run `./kdam_gcs` (needs
  `libmpv`, plus `speech-dispatcher` for voice). On first run it offers to add
  itself to the app menu (`~/.local/share/kdam-gcs`).
- **Android:** `kdam_gcs.apk`.

## Building from source
Install [Flutter](https://docs.flutter.dev/get-started/install) (stable), then:

```bash
flutter pub get
flutter build apk --release      # Android
flutter build linux --release    # Linux (needs libmpv-dev, libgtk-3-dev)
flutter build windows --release  # Windows (run on Windows with Visual Studio)
```

For testing against a simulator (ArduPilot SITL / MAVProxy forwarding to UDP):
`flutter run --dart-define=DRONE_HOST=127.0.0.1`.

## ⚠️ Safety
This is hobby software. It is provided **as is, with no warranty**. Drones can
hurt people and damage property. Test new setups with the **propellers off**,
keep a way to take manual control with an RC transmitter, and follow your local
drone laws. You use this software at your own risk.

## License
MIT, see [LICENSE](LICENSE). Third-party components and map data are listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Not affiliated with or endorsed by ArduPilot, Esri or OpenStreetMap.
