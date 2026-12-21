import 'dart:io' show Platform, exit;
import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../version.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' hide Path;
import 'package:permission_handler/permission_handler.dart';

import 'package:kdam_gcs/screens/prearm_screen.dart';
import 'package:kdam_gcs/screens/log_screen.dart';
import 'package:kdam_gcs/screens/video_screen.dart';
import 'package:kdam_gcs/screens/geofence_screen.dart';
import '../screens/map_screen.dart';
import '../services/bluetooth_service.dart';
import '../models/param_store.dart';
import 'setup_screen.dart';
import 'health_screen.dart';
import '../models/param_backup.dart';
import '../utils/vehicle_modes.dart';
import '../services/voice_service.dart';
import '../models/drone_state.dart';
import '../widgets/flight/attitude_indicator.dart';
import '../widgets/flight/slide_to_confirm.dart';
import '../widgets/flight/gcs_ui.dart';
import '../widgets/flight/link_picker.dart';
import '../services/installer.dart';

/// Main flight screen: full-screen map with HUD overlays, in the style of
/// commercial drone apps.
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}


class _HomePageState extends State<HomePage> {
  final BluetoothService _bluetooth = BluetoothService();
  final DroneState _state = DroneState();
  late final ParamStore _params = ParamStore(_bluetooth);
  late final VoiceService _voice = VoiceService(_state, _params);
  bool _autoBackupDone = false;
  final MapController _map = MapController();
  final GlobalKey<ScaffoldState> _scaffold = GlobalKey();
  StreamSubscription? _telemetrySub;
  Timer? _clock;

  // kept for the mission / geofence screens
  final ValueNotifier<double> _latNotifier = ValueNotifier(11.5564);
  final ValueNotifier<double> _lonNotifier = ValueNotifier(104.9282);

  bool _connecting = false;
  LinkChoice _link = const LinkChoice.auto();
  DateTime _nextAutoTry = DateTime.fromMillisecondsSinceEpoch(0);
  bool _manualDisconnect = false; // user pressed disconnect: stop auto-connect
  bool _follow = true;
  bool _satellite = true;
  bool _mapReady = false;
  LatLng? _lastCentered;

  List<String> get _modes => VehicleModes.quickModes(_state.kind);

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    Permission.location.request().catchError((_) => PermissionStatus.denied);
    _state.addListener(_onState);
    _params.addListener(_onParams);
    _voice; // start listening
    // desktop zip / tarball run: offer to install (Start menu / app menu)
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (await Installer.shouldPrompt() && mounted) _offerInstall();
    });
    // once a second: refresh clock-based values (flight time, link age)
    // and keep trying to connect until the drone answers
    _clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() {});
      if (!_state.connected &&
          !_connecting &&
          !_manualDisconnect &&
          DateTime.now().isAfter(_nextAutoTry)) {
        _connect(auto: true);
      }
    });
  }

  @override
  void dispose() {
    _clock?.cancel();
    _telemetrySub?.cancel();
    _state.removeListener(_onState);
    _params.removeListener(_onParams);
    _voice.dispose();
    _state.dispose();
    _params.dispose();
    _bluetooth.dispose();
    _latNotifier.dispose();
    _lonNotifier.dispose();
    super.dispose();
  }

  /// First full parameter download of a session -> automatic backup.
  void _onParams() {
    if (_autoBackupDone || !_params.complete) return;
    _autoBackupDone = true;
    ParamBackups.autoBackup(Map.of(_params.values)).catchError((_) => null);
  }

  void _onState() {
    final pos = _state.position;
    if (pos == null) return;
    _latNotifier.value = pos.latitude;
    _lonNotifier.value = pos.longitude;
    if (_follow && _mapReady && pos != _lastCentered) {
      _lastCentered = pos;
      _map.move(pos, _map.camera.zoom);
    }
  }

  // ── connection ───────────────────────────────────────────
  Future<void> _connect({bool auto = false}) async {
    if (_connecting) return;
    if (_state.connected) {
      _manualDisconnect = true;
      _bluetooth.disconnect();
      _state.setConnected(false);
      _toast('Disconnected', GcsUi.muted);
      return;
    }
    if (!auto) _manualDisconnect = false;
    setState(() => _connecting = true);
    await _telemetrySub?.cancel();
    _telemetrySub = null;
    final link = _link;
    final ok = switch (link.kind) {
      LinkKind.auto => await _bluetooth.connectAuto(),
      LinkKind.serial => await _bluetooth.connectSerial(link.port, baud: link.baud),
      LinkKind.udp => await _bluetooth.connect(link.host, link.netPort),
      LinkKind.tcp => await _bluetooth.connectTcp(link.host, link.netPort),
    };
    if (!mounted) return;
    // nothing found: wait a few seconds before scanning again (scanning every
    // second kept the CPU busy and the ports churning)
    _nextAutoTry = DateTime.now().add(const Duration(seconds: 3));
    setState(() => _connecting = false);
    if (ok) {
      _state.setConnected(true);
      _telemetrySub = _bluetooth.telemetryStream.listen(_state.handle);
      _toast('Connected via ${_bluetooth.linkName}', GcsUi.ok);
      // tell the user what kind of vehicle answered once its heartbeat is in
      Timer(const Duration(milliseconds: 2500), () {
        if (!mounted || !_state.connected) return;
        if (!_state.isArduPilot) {
          _toast('This FC is not running ArduPilot: only basic telemetry will work.', GcsUi.warn);
        } else if (!_state.isCopter) {
          _toast('${VehicleModes.label(_state.kind)} detected: flight screen works, '
              'Vehicle setup is made for copters.', GcsUi.warn);
        }
      });
      // full parameter list in the background (auto backup, battery limits)
      Timer(const Duration(seconds: 3), () {
        if (_bluetooth.isConnected && !_params.complete && !_params.loading) _params.loadAll();
      });
    } else if (!auto) {
      _toast(
          switch (link.kind) {
            LinkKind.serial => 'No MAVLink on ${link.port} @ ${link.baud}.',
            LinkKind.udp => 'No MAVLink on UDP ${link.netPort}. Is this PC on the drone WiFi?',
            LinkKind.tcp => 'No MAVLink from ${link.host}:${link.netPort}.',
            _ => null,
          } ??
          ((Platform.isLinux || Platform.isWindows)
              ? 'No drone data. Plug in the LoRa ground unit / FC by USB, or pick WiFi/UDP in Connection.'
              : 'No drone data. Join the drone\'s WiFi (DroneLink, or any MAVLink WiFi on UDP 14550) and power the FC.'),
          GcsUi.danger);
    }
  }

  /// "Install KDAM GCS?" dialog: copies the app to a fixed folder and adds a
  /// Start-menu / app-menu entry so it shows up in search.
  Future<void> _offerInstall({bool fromMenu = false}) async {
    final win = Platform.isWindows;
    bool desktopIcon = false;
    final where = win ? 'the Start menu' : 'the app menu';
    final answer = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          backgroundColor: GcsUi.bg,
          title: const Text('Install KDAM GCS?', style: TextStyle(color: Colors.white)),
          content: SizedBox(
            width: 420,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (Installer.runningFromTemp)
                const Padding(
                  padding: EdgeInsets.only(bottom: 10),
                  child: Text(
                      'It looks like the app is running from a temporary folder (inside a zip). '
                      'Installing copies it out so it keeps working.',
                      style: TextStyle(color: GcsUi.warn)),
                ),
              Text(
                  'Copies the app to\n${Installer.installDir}\nand adds it to $where, '
                  'so you can open it from ${win ? 'Windows search' : 'the app search'}. '
                  'No admin rights needed.',
                  style: const TextStyle(color: GcsUi.muted)),
              if (win)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: desktopIcon,
                  activeColor: GcsUi.accent,
                  onChanged: (v) => setD(() => desktopIcon = v ?? false),
                  title: const Text('Also add a desktop icon', style: TextStyle(color: Colors.white)),
                ),
            ]),
          ),
          actions: [
            if (!fromMenu)
              TextButton(
                  onPressed: () => Navigator.pop(ctx, 'never'),
                  child: const Text("Don't ask again", style: TextStyle(color: GcsUi.muted))),
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Not now', style: TextStyle(color: GcsUi.muted))),
            ElevatedButton(
              onPressed: () => Navigator.pop(ctx, 'install'),
              style: ElevatedButton.styleFrom(backgroundColor: GcsUi.accent, foregroundColor: Colors.black),
              child: const Text('INSTALL', style: TextStyle(fontWeight: FontWeight.w800)),
            ),
          ],
        ),
      ),
    );
    if (answer == 'never') await Installer.neverAsk();
    if (answer != 'install' || !mounted) return;
    try {
      final relaunch = await Installer.install(desktopShortcut: desktopIcon);
      if (!mounted) return;
      setState(() {});
      if (relaunch) {
        _bluetooth.disconnect(); // free the serial port for the new copy
        await Installer.relaunchInstalled();
        exit(0);
      }
      _toast('Installed: search for "KDAM GCS" in $where.', GcsUi.ok);
    } catch (e) {
      if (mounted) _toast('Install failed: $e', GcsUi.danger);
    }
  }

  Future<void> _chooseLink() async {
    final choice = await pickLink(context, _link);
    if (choice == null || !mounted) return;
    setState(() {
      _link = choice;
      _manualDisconnect = false;
      _nextAutoTry = DateTime.fromMillisecondsSinceEpoch(0);
    });
    if (!_connecting && !_state.connected) _connect();
  }

  void _toast(String msg, Color color) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        behavior: SnackBarBehavior.floating,
        width: 420,
        backgroundColor: GcsUi.panel,
        content: Row(children: [
          Icon(Icons.circle, size: 10, color: color),
          const SizedBox(width: 10),
          Expanded(
              child: Text(msg, style: const TextStyle(color: Colors.white))),
        ]),
      ));
  }

  // ── dialogs ──────────────────────────────────────────────
  Widget _sheet({required double width, required Widget child, double? height}) {
    return Center(
      child: Container(
        width: width,
        height: height,
        margin: const EdgeInsets.all(16),
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: GcsUi.bg,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: GcsUi.stroke),
        ),
        child: child,
      ),
    );
  }

  void _confirm({
    required String title,
    required String detail,
    required String slideLabel,
    required Color color,
    required IconData icon,
    required VoidCallback action,
  }) {
    if (!_state.connected) {
      _toast('Connect to the drone first', GcsUi.warn);
      return;
    }
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _sheet(
        width: 440,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Row(children: [
            Icon(icon, color: color),
            const SizedBox(width: 10),
            Text(title,
                style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: Colors.white)),
            const Spacer(),
            IconButton(
                onPressed: () => Navigator.pop(ctx),
                icon: const Icon(Icons.close, color: GcsUi.muted)),
          ]),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: Text(detail, style: const TextStyle(color: GcsUi.muted)),
          ),
          const SizedBox(height: 18),
          SlideToConfirm(
            label: slideLabel,
            color: color,
            icon: icon,
            onConfirmed: () {
              Navigator.pop(ctx);
              action();
            },
          ),
        ]),
      ),
    );
  }

  void _armDisarm() {
    final arming = !_state.armed;
    _confirm(
      title: arming ? 'Arm motors' : 'Disarm motors',
      detail: arming
          ? 'Props will be able to spin. Keep clear of the drone.'
          : 'Motors stop immediately. Only disarm on the ground.',
      slideLabel: arming ? 'SLIDE TO ARM' : 'SLIDE TO DISARM',
      color: arming ? GcsUi.warn : GcsUi.danger,
      icon: arming ? Icons.power_settings_new : Icons.power_off,
      action: () {
        _bluetooth.sendArm(arming);
        _toast(arming ? 'Arm command sent' : 'Disarm command sent',
            GcsUi.accent);
      },
    );
  }

  void _land() => _confirm(
        title: 'Land',
        detail: 'The drone will descend and land where it is.',
        slideLabel: 'SLIDE TO LAND',
        color: GcsUi.warn,
        icon: Icons.flight_land,
        action: () => _bluetooth.sendMode('LAND'),
      );

  void _rtl() => _confirm(
        title: 'Return to home',
        detail: 'The drone will climb to RTL altitude, fly home and land.',
        slideLabel: 'SLIDE TO RETURN',
        color: GcsUi.accent,
        icon: Icons.home,
        action: () => _bluetooth.sendRTL(),
      );

  void _startMission() => _confirm(
        title: 'Start mission',
        detail: 'Switches to AUTO and flies the uploaded waypoints.',
        slideLabel: 'SLIDE TO START',
        color: GcsUi.ok,
        icon: Icons.play_arrow,
        action: () => _bluetooth.sendMissionStart(),
      );

  void _pickMode() {
    if (!_state.connected) {
      _toast('Connect to the drone first', GcsUi.warn);
      return;
    }
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _sheet(
        width: 480,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Align(
            alignment: Alignment.centerLeft,
            child: Text('Flight mode',
                style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    color: Colors.white)),
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: _modes.map((m) {
              final sel = m == _state.mode;
              return InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () {
                  Navigator.pop(ctx);
                  _bluetooth.sendMode(m);
                  _toast('Mode $m requested', GcsUi.accent);
                },
                child: Container(
                  width: 104,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: sel
                        ? GcsUi.accent
                        : Colors.white.withValues(alpha: 0.06),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(m.replaceAll('_', ' '),
                      style: TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 12,
                          color: sel ? Colors.black : Colors.white)),
                ),
              );
            }).toList(),
          ),
        ]),
      ),
    );
  }

  void _showMessages() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => _sheet(
        width: 560,
        height: MediaQuery.of(ctx).size.height * 0.75,
        child: Column(children: [
          const Align(
            alignment: Alignment.centerLeft,
            child: Text('Messages from the flight controller',
                style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                    color: Colors.white)),
          ),
          const SizedBox(height: 10),
          Expanded(
            child: _state.messages.isEmpty
                ? const Center(
                    child: Text('No messages yet',
                        style: TextStyle(color: GcsUi.muted)))
                : ListView.separated(
                    itemCount: _state.messages.length,
                    separatorBuilder: (_, __) =>
                        const Divider(color: GcsUi.stroke, height: 1),
                    itemBuilder: (_, i) {
                      final m = _state.messages[i];
                      final t = m.time;
                      final color = m.isError
                          ? GcsUi.danger
                          : m.isWarning
                              ? GcsUi.warn
                              : GcsUi.accent;
                      return ListTile(
                        dense: true,
                        leading: Icon(_severityIcon(m), color: color),
                        title: Text(m.text,
                            style: const TextStyle(color: Colors.white)),
                        trailing: Text(
                            '${t.hour.toString().padLeft(2, '0')}:'
                            '${t.minute.toString().padLeft(2, '0')}:'
                            '${t.second.toString().padLeft(2, '0')}',
                            style: const TextStyle(
                                color: GcsUi.muted, fontSize: 12)),
                      );
                    },
                  ),
          ),
        ]),
      ),
    );
  }

  IconData _severityIcon(FcMessage m) => m.isError
      ? Icons.error
      : m.isWarning
          ? Icons.warning_amber
          : Icons.info_outline;

  void _open(Widget screen) {
    Navigator.pop(context); // close drawer
    Navigator.push(context, MaterialPageRoute(builder: (_) => screen));
  }

  // ── build ────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      key: _scaffold,
      backgroundColor: GcsUi.bg,
      drawer: _buildDrawer(),
      body: ListenableBuilder(
        listenable: _state,
        builder: (context, _) {
          final size = MediaQuery.of(context).size;
          final hudSize = math.min(size.shortestSide * 0.42, 250.0);
          return Stack(children: [
            // separate layers: the HUD repaints 15x/s, the map tiles don't need to
            Positioned.fill(child: RepaintBoundary(child: _buildMap())),
            // dark vignette at top and bottom so the HUD stays readable
            const Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Color(0xB3000000),
                        Color(0x00000000),
                        Color(0x00000000),
                        Color(0x99000000),
                      ],
                      stops: [0, 0.18, 0.7, 1],
                    ),
                  ),
                ),
              ),
            ),
            Positioned(top: 0, left: 0, right: 0, child: _buildTopBar()),
            Positioned(
                top: 64, left: 0, right: 0, child: _buildMessageBanner()),
            Positioned(
              left: 12,
              top: 0,
              bottom: hudSize * 0.5,
              child: Center(child: _buildActionRail()),
            ),
            Positioned(
              right: 12,
              top: 0,
              bottom: 0,
              child: Center(child: _buildMapControls()),
            ),
            Positioned(
              left: 12,
              bottom: 12,
              child: RepaintBoundary(
                child: AttitudeIndicator(
                  roll: _state.roll,
                  pitch: _state.pitch,
                  heading: _state.heading,
                  size: hudSize,
                ),
              ),
            ),
            Positioned(
              left: hudSize + 24,
              right: 76,
              bottom: 12,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: _buildTelemetryStrip(),
              ),
            ),
            if (!_state.connected) Center(child: _buildConnectCard()),
          ]);
        },
      ),
    );
  }

  Widget _buildMap() {
    final pos = _state.position;
    return FlutterMap(
      mapController: _map,
      options: MapOptions(
        initialCenter: pos ?? LatLng(_latNotifier.value, _lonNotifier.value),
        initialZoom: 17,
        backgroundColor: GcsUi.bg,
        interactionOptions: const InteractionOptions(
          flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
        ),
        onMapReady: () => _mapReady = true,
        onPositionChanged: (camera, hasGesture) {
          if (hasGesture && _follow) setState(() => _follow = false);
        },
      ),
      children: [
        TileLayer(
          urlTemplate: _satellite ? GcsUi.satelliteTiles : GcsUi.streetTiles,
          userAgentPackageName: 'com.kdam.gcs',
          maxNativeZoom: 19,
        ),
        if (_state.trail.length > 1)
          PolylineLayer(polylines: [
            Polyline(
              points: List.of(_state.trail),
              color: GcsUi.accent,
              strokeWidth: 3,
            ),
          ]),
        if (_state.home != null && pos != null)
          PolylineLayer(polylines: [
            Polyline(
              points: [_state.home!, pos],
              color: Colors.white54,
              strokeWidth: 1.5,
              pattern: StrokePattern.dashed(segments: const [8, 6]),
            ),
          ]),
        MarkerLayer(markers: [
          if (_state.home != null)
            Marker(
              point: _state.home!,
              width: 34,
              height: 34,
              child: const HomeMarker(),
            ),
          if (pos != null)
            Marker(
              point: pos,
              width: 56,
              height: 56,
              child: Transform.rotate(
                angle: _state.heading * math.pi / 180,
                child: const DroneMarker(),
              ),
            ),
        ]),
        GcsUi.mapAttribution(satellite: _satellite),
      ],
    );
  }

  Widget _panel({required Widget child, EdgeInsets? padding}) => Container(
        padding: padding ??
            const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: GcsUi.panel,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: GcsUi.stroke),
        ),
        child: child,
      );

  Widget _buildTopBar() {
    final s = _state;
    final link = s.linkAlive;
    final batt = s.batteryPercent;
    final battColor = batt > 40
        ? GcsUi.ok
        : batt > 20
            ? GcsUi.warn
            : GcsUi.danger;
    final gpsColor = s.fixType >= 3 && s.satellites >= 6
        ? GcsUi.ok
        : s.fixType >= 2
            ? GcsUi.warn
            : GcsUi.danger;

    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
        child: Row(children: [
          _roundIcon(Icons.menu, () => _scaffold.currentState?.openDrawer()),
          const SizedBox(width: 8),
          // flight mode
          InkWell(
            onTap: _pickMode,
            borderRadius: BorderRadius.circular(14),
            child: _panel(
              child: Row(children: [
                Text(s.connected ? s.mode.replaceAll('_', ' ') : 'NO LINK',
                    style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w800,
                        fontSize: 15,
                        letterSpacing: 0.8)),
                const SizedBox(width: 4),
                const Icon(Icons.expand_more, color: GcsUi.muted, size: 18),
              ]),
            ),
          ),
          const SizedBox(width: 8),
          // arm state
          _panel(
            child: Row(children: [
              Icon(Icons.circle,
                  size: 10,
                  color: !s.connected
                      ? GcsUi.muted
                      : s.armed
                          ? GcsUi.danger
                          : GcsUi.ok),
              const SizedBox(width: 6),
              Text(
                !s.connected
                    ? '---'
                    : s.armed
                        ? 'ARMED'
                        : 'DISARMED',
                style: TextStyle(
                    color: s.armed ? GcsUi.danger : Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 13),
              ),
            ]),
          ),
          const Spacer(),
          // gps
          _panel(
            child: Row(children: [
              Icon(Icons.satellite_alt, size: 18, color: gpsColor),
              const SizedBox(width: 6),
              Text('${s.satellites}',
                  style: const TextStyle(
                      color: Colors.white, fontWeight: FontWeight.w700)),
              const SizedBox(width: 6),
              Text(s.gpsLabel,
                  style: TextStyle(
                      color: gpsColor,
                      fontSize: 11,
                      fontWeight: FontWeight.w700)),
            ]),
          ),
          const SizedBox(width: 8),
          // vibration (tap for details)
          if (s.hasVibe) ...[
            InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: () => Navigator.push(
                  context, MaterialPageRoute(builder: (_) => HealthScreen(state: _state))),
              child: _panel(
                child: Row(children: [
                  Icon(Icons.vibration,
                      size: 18, color: [GcsUi.ok, GcsUi.warn, GcsUi.danger][s.vibeLevel]),
                  const SizedBox(width: 6),
                  Text(s.vibeMax.toStringAsFixed(0),
                      style: TextStyle(
                          color: s.vibeLevel == 0 ? Colors.white : [GcsUi.ok, GcsUi.warn, GcsUi.danger][s.vibeLevel],
                          fontWeight: FontWeight.w700,
                          fontFeatures: const [FontFeature.tabularFigures()])),
                ]),
              ),
            ),
            const SizedBox(width: 8),
          ],
          // link
          _panel(
            child: Row(children: [
              Icon(link ? Icons.wifi : Icons.wifi_off,
                  size: 18, color: link ? GcsUi.ok : GcsUi.danger),
              const SizedBox(width: 6),
              Text(link ? 'LINK' : 'LOST',
                  style: TextStyle(
                      color: link ? Colors.white : GcsUi.danger,
                      fontWeight: FontWeight.w700,
                      fontSize: 12)),
            ]),
          ),
          const SizedBox(width: 8),
          // battery
          _panel(
            child: Row(children: [
              Icon(_batteryIcon(batt), size: 18, color: battColor),
              const SizedBox(width: 4),
              Text('${batt.toStringAsFixed(0)}%',
                  style: TextStyle(
                      color: battColor, fontWeight: FontWeight.w800)),
              const SizedBox(width: 8),
              Text('${s.voltage.toStringAsFixed(1)} V',
                  style: const TextStyle(color: Colors.white70, fontSize: 12)),
            ]),
          ),
          const SizedBox(width: 8),
          // flight time
          _panel(
            child: Row(children: [
              const Icon(Icons.timer_outlined, size: 18, color: GcsUi.muted),
              const SizedBox(width: 6),
              Text(s.flightTime,
                  style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      fontFeatures: [FontFeature.tabularFigures()])),
            ]),
          ),
          const SizedBox(width: 8),
          _roundIcon(
            s.connected ? Icons.link_off : Icons.link,
            _connect,
            color: s.connected ? GcsUi.ok : Colors.white,
          ),
        ]),
      ),
    );
  }

  IconData _batteryIcon(double pct) {
    if (pct > 85) return Icons.battery_full;
    if (pct > 60) return Icons.battery_5_bar;
    if (pct > 40) return Icons.battery_4_bar;
    if (pct > 20) return Icons.battery_2_bar;
    return Icons.battery_alert;
  }

  Widget _roundIcon(IconData icon, VoidCallback onTap,
      {Color color = Colors.white}) {
    return Material(
      color: GcsUi.panel,
      shape: const CircleBorder(side: BorderSide(color: GcsUi.stroke)),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Icon(icon, color: color, size: 22),
        ),
      ),
    );
  }

  Widget _buildMessageBanner() {
    final m = _state.latestMessage;
    if (m == null || DateTime.now().difference(m.time).inSeconds > 8) {
      return const SizedBox.shrink();
    }
    final color = m.isError
        ? GcsUi.danger
        : m.isWarning
            ? GcsUi.warn
            : GcsUi.accent;
    return Center(
      child: GestureDetector(
        onTap: _showMessages,
        child: Container(
          constraints: const BoxConstraints(maxWidth: 520),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.18),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: color.withValues(alpha: 0.7)),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(_severityIcon(m), color: color, size: 18),
            const SizedBox(width: 8),
            Flexible(
              child: Text(m.text,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      color: Colors.white, fontWeight: FontWeight.w600)),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _buildActionRail() {
    final armed = _state.armed;
    return _panel(
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        _railButton(
          armed ? Icons.power_off : Icons.power_settings_new,
          armed ? 'DISARM' : 'ARM',
          armed ? GcsUi.danger : GcsUi.warn,
          _armDisarm,
        ),
        _railButton(Icons.flight_land, 'LAND', Colors.white, _land),
        _railButton(Icons.home_outlined, 'RTL', Colors.white, _rtl),
        _railButton(
            Icons.play_arrow_rounded, 'MISSION', Colors.white, _startMission),
        _railButton(Icons.forum_outlined, 'MSGS', Colors.white, _showMessages),
      ]),
    );
  }

  Widget _railButton(
      IconData icon, String label, Color color, VoidCallback onTap) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: SizedBox(
        width: 58,
        height: 56,
        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
          Icon(icon, color: color, size: 24),
          const SizedBox(height: 2),
          Text(label,
              style: TextStyle(
                  color: color, fontSize: 9.5, fontWeight: FontWeight.w700)),
        ]),
      ),
    );
  }

  Widget _buildMapControls() {
    return Column(mainAxisSize: MainAxisSize.min, children: [
      _roundIcon(
        _follow ? Icons.gps_fixed : Icons.gps_not_fixed,
        () {
          setState(() => _follow = true);
          final p = _state.position;
          if (p != null && _mapReady) _map.move(p, _map.camera.zoom);
        },
        color: _follow ? GcsUi.accent : Colors.white,
      ),
      const SizedBox(height: 10),
      _roundIcon(_satellite ? Icons.map_outlined : Icons.satellite_alt,
          () => setState(() => _satellite = !_satellite)),
      const SizedBox(height: 10),
      _roundIcon(Icons.add, () {
        if (_mapReady) _map.move(_map.camera.center, _map.camera.zoom + 1);
      }),
      const SizedBox(height: 10),
      _roundIcon(Icons.remove, () {
        if (_mapReady) _map.move(_map.camera.center, _map.camera.zoom - 1);
      }),
    ]);
  }

  Widget _buildTelemetryStrip() {
    final s = _state;
    final dist = s.distanceHome;
    Widget cell(String label, String value, String unit) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label,
                  style: const TextStyle(
                      color: GcsUi.muted,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1)),
              const SizedBox(height: 2),
              Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Text(value,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 22,
                            fontWeight: FontWeight.w800,
                            fontFeatures: [FontFeature.tabularFigures()])),
                    const SizedBox(width: 3),
                    Text(unit,
                        style:
                            const TextStyle(color: GcsUi.muted, fontSize: 12)),
                  ]),
            ]),
      );
    }

    Widget divider() => Container(width: 1, height: 34, color: GcsUi.stroke);

    return _panel(
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          cell('ALT', s.relAlt.toStringAsFixed(1), 'm'),
          divider(),
          cell('V.S', '${s.climb >= 0 ? '+' : ''}${s.climb.toStringAsFixed(1)}',
              'm/s'),
          divider(),
          cell('H.S', s.groundSpeed.toStringAsFixed(1), 'm/s'),
          divider(),
          cell('DIST', dist == null ? '--' : dist.toStringAsFixed(0), 'm'),
          divider(),
          cell('THR', '${s.throttle}', '%'),
          if (s.current != null) ...[
            divider(),
            cell('CURR', s.current!.toStringAsFixed(1), 'A'),
          ],
        ]),
      ),
    );
  }

  Widget _buildConnectCard() {
    return Container(
      width: 360,
      padding: const EdgeInsets.all(22),
      decoration: BoxDecoration(
        color: GcsUi.panel,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: GcsUi.stroke),
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(14),
          child: Image.asset('assets/logo.png', width: 64, height: 64),
        ),
        const SizedBox(height: 10),
        Text(_manualDisconnect ? 'Disconnected' : 'Searching for drone...',
            style: TextStyle(
                color: Colors.white,
                fontSize: 18,
                fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        Text(
            switch (_link.kind) {
              LinkKind.auto => BluetoothService.isDesktop
                  ? 'Plug the LoRa ground unit or the flight controller into USB. '
                      'The app connects automatically. For WiFi, pick WiFi / UDP below.'
                  : 'Join the DroneLink WiFi and power the flight controller. '
                      'The app connects automatically.',
              _ => 'Trying ${_link.label}...',
            },
            textAlign: TextAlign.center,
            style: TextStyle(color: GcsUi.muted)),
        const SizedBox(height: 12),
        TextButton.icon(
          onPressed: _chooseLink,
          icon: const Icon(Icons.settings_input_component, size: 18, color: GcsUi.accent),
          label: Text('Connection: ${_link.label}',
              style: const TextStyle(color: GcsUi.accent)),
        ),
        const SizedBox(height: 18),
        SizedBox(
          width: double.infinity,
          height: 48,
          child: ElevatedButton.icon(
            onPressed: _connecting ? null : _connect,
            style: ElevatedButton.styleFrom(
              backgroundColor: GcsUi.accent,
              foregroundColor: Colors.black,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14)),
            ),
            icon: _connecting
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: Colors.black))
                : const Icon(Icons.link),
            label: Text(_connecting ? 'CONNECTING...' : 'CONNECT',
                style: const TextStyle(fontWeight: FontWeight.w800)),
          ),
        ),
      ]),
    );
  }

  Widget _buildDrawer() {
    Widget item(IconData icon, String title, String sub, Widget screen) =>
        ListTile(
          leading: Icon(icon, color: GcsUi.accent),
          title: Text(title,
              style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600)),
          subtitle: Text(sub,
              style: const TextStyle(color: GcsUi.muted, fontSize: 12)),
          onTap: () => _open(screen),
        );
    return Drawer(
      backgroundColor: GcsUi.bg,
      child: SafeArea(
        child: ListView(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
            child: Row(children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(9),
                child: Image.asset('assets/logo.png', width: 38, height: 38),
              ),
              const SizedBox(width: 12),
              const Text('KDAM GCS',
                  style: TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.5)),
            ]),
          ),
          const Divider(color: GcsUi.stroke),
          item(Icons.build_circle_outlined, 'Vehicle setup',
              'Frame, calibration, ports, modes, failsafe, motors',
              SetupScreen(link: _bluetooth, params: _params, state: _state)),
          item(
              Icons.route,
              'Mission planner',
              'Waypoints: plan, upload, download',
              MapScreen(
                bluetooth: _bluetooth,
                initialLat: _latNotifier.value,
                initialLon: _lonNotifier.value,
                latNotifier: _latNotifier,
                lonNotifier: _lonNotifier,
                state: _state,
              )),
          item(
              Icons.fence,
              'Geofence',
              'Keep the drone inside an area',
              GeofenceScreen(
                bluetooth: _bluetooth,
                initialLat: _latNotifier.value,
                initialLon: _lonNotifier.value,
                latNotifier: _latNotifier,
                lonNotifier: _lonNotifier,
              )),
          item(Icons.vibration, 'Vibration & health', 'Vibration, clipping, EKF',
              HealthScreen(state: _state)),
          item(Icons.verified_user_outlined, 'Pre-arm checks',
              'What is blocking arming', PrearmScreen(bluetooth: _bluetooth)),
          item(Icons.description_outlined, 'Logs', 'Flight logs',
              LogScreen(bluetooth: _bluetooth)),
          item(Icons.videocam_outlined, 'FPV video', 'Camera feed',
              const VideoScreen()),
          const Divider(color: GcsUi.stroke),
          ListenableBuilder(
            listenable: _voice,
            builder: (context, _) => SwitchListTile(
              secondary: Icon(_voice.enabled ? Icons.record_voice_over : Icons.voice_over_off,
                  color: GcsUi.accent),
              title: const Text('Voice callouts',
                  style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
              subtitle: Text(
                  _voice.available
                      ? 'Arm, modes, battery, vibration, failsafes'
                      : 'No speech engine found${Platform.isLinux ? ' (install speech-dispatcher)' : ''}',
                  style: const TextStyle(color: GcsUi.muted, fontSize: 12)),
              value: _voice.enabled,
              activeThumbColor: GcsUi.accent,
              onChanged: (v) => _voice.setEnabled(v),
            ),
          ),
          if (Installer.supported && !Installer.isInstalled)
            ListTile(
              leading: const Icon(Icons.install_desktop, color: GcsUi.accent),
              title: Text(Platform.isWindows ? 'Add to Start menu' : 'Add to app menu',
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
              subtitle: const Text('Install, so you can find it in search',
                  style: TextStyle(color: GcsUi.muted, fontSize: 12)),
              onTap: () {
                Navigator.pop(context);
                _offerInstall(fromMenu: true);
              },
            ),
          ListTile(
            leading: const Icon(Icons.info_outline, color: GcsUi.accent),
            title: const Text('About KDAM GCS',
                style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
            subtitle: const Text('Version, license, safety notice',
                style: TextStyle(color: GcsUi.muted, fontSize: 12)),
            onTap: () => showAboutDialog(
              context: context,
              applicationName: 'KDAM GCS',
              applicationVersion: kAppVersion,
              applicationIcon: ClipRRect(
                borderRadius: BorderRadius.circular(9),
                child: Image.asset('assets/logo.png', width: 48, height: 48),
              ),
              applicationLegalese: '© 2026 kakada4life. MIT License.\n\n'
                  'Experimental hobby software, provided "as is" without warranty. '
                  'You are responsible for flying safely and legally. Always keep '
                  'a way to take manual control, and test new setups with props off.\n\n'
                  'Not affiliated with or endorsed by ArduPilot, Esri or OpenStreetMap. '
                  'Map data: © OpenStreetMap contributors; imagery: Esri, Maxar, '
                  'Earthstar Geographics, GIS User Community.',
            ),
          ),
        ]),
      ),
    );
  }
}
