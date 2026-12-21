import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:geolocator/geolocator.dart';
import '../models/drone_state.dart';
import '../services/bluetooth_service.dart';
import '../widgets/flight/gcs_ui.dart';

/// Mission planner: tap the map to add waypoints, long-press and drag to
/// move them, set altitudes, then upload to the flight controller.
class MapScreen extends StatefulWidget {
  final BluetoothService bluetooth;
  final double initialLat;
  final double initialLon;
  final ValueNotifier<double> latNotifier;
  final ValueNotifier<double> lonNotifier;
  final DroneState? state; // live drone position/home, if available

  const MapScreen({
    super.key,
    required this.bluetooth,
    required this.initialLat,
    required this.initialLon,
    required this.latNotifier,
    required this.lonNotifier,
    this.state,
  });

  @override
  State<MapScreen> createState() => _MapScreenState();
}

class _Wp {
  LatLng pos;
  double alt;
  _Wp(this.pos, this.alt);
}

enum _EndAction { rtl, land, hover }

class _MapScreenState extends State<MapScreen> {
  static const _cruiseSpeed = 10.0; // m/s, ArduCopter WPNAV_SPEED default
  static const _climbSpeed = 2.5; // m/s, WPNAV_SPEED_UP default

  final MapController _map = MapController();
  final GlobalKey _mapKey = GlobalKey();
  final Distance _dist = const Distance();

  final List<_Wp> _wps = [];
  final List<List<_Wp>> _undo = [];
  int? _selected;
  double _takeoffAlt = 20;
  double _newWpAlt = 30;
  _EndAction _end = _EndAction.rtl;

  bool _mapReady = false;
  bool _satellite = true;
  bool _uploading = false;
  bool _downloading = false;
  int _upSent = 0, _upTotal = 0;
  LatLng? _myLocation;

  DroneState? get _s => widget.state;

  @override
  void initState() {
    super.initState();
    _s?.addListener(_onState);
    _getMyLocation();
  }

  @override
  void dispose() {
    _s?.removeListener(_onState);
    super.dispose();
  }

  void _onState() {
    if (mounted) setState(() {});
  }

  Future<void> _getMyLocation() async {
    try {
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      if (perm == LocationPermission.denied ||
          perm == LocationPermission.deniedForever) {
        return;
      }
      final p = await Geolocator.getCurrentPosition(
          locationSettings:
              const LocationSettings(accuracy: LocationAccuracy.high));
      if (mounted) setState(() => _myLocation = LatLng(p.latitude, p.longitude));
    } catch (_) {
      // no location service (e.g. desktop) - fine, map still works
    }
  }

  // ── derived values ───────────────────────────────────────
  LatLng get _initialCenter =>
      _s?.position ?? _s?.home ?? LatLng(widget.initialLat, widget.initialLon);

  /// Where the mission starts from: home, else the drone, else my phone.
  LatLng? get _start => _s?.home ?? _s?.position ?? _myLocation;

  double _segLen(LatLng a, LatLng b) => _dist.as(LengthUnit.Meter, a, b);

  double get _totalDistance {
    double d = 0;
    final start = _start;
    if (start != null && _wps.isNotEmpty) d += _segLen(start, _wps.first.pos);
    for (int i = 1; i < _wps.length; i++) {
      d += _segLen(_wps[i - 1].pos, _wps[i].pos);
    }
    if (_end == _EndAction.rtl && start != null && _wps.isNotEmpty) {
      d += _segLen(_wps.last.pos, start);
    }
    return d;
  }

  Duration get _estTime {
    if (_wps.isEmpty) return Duration.zero;
    final maxAlt = _wps.map((w) => w.alt).fold(_takeoffAlt, math.max);
    final secs = _totalDistance / _cruiseSpeed +
        _takeoffAlt / _climbSpeed +
        (maxAlt - _takeoffAlt).abs() / _climbSpeed +
        (_end == _EndAction.hover ? 0 : maxAlt / 1.5); // descent to land
    return Duration(seconds: secs.round());
  }

  String _fmtDist(double m) =>
      m >= 1000 ? '${(m / 1000).toStringAsFixed(2)} km' : '${m.round()} m';

  String _fmtTime(Duration d) =>
      '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

  // ── editing ──────────────────────────────────────────────
  void _snapshot() {
    _undo.add(_wps.map((w) => _Wp(w.pos, w.alt)).toList());
    if (_undo.length > 50) _undo.removeAt(0);
  }

  void _addWp(LatLng p) {
    _snapshot();
    setState(() {
      _wps.add(_Wp(p, _newWpAlt));
      _selected = _wps.length - 1;
    });
  }

  void _deleteWp(int i) {
    _snapshot();
    setState(() {
      _wps.removeAt(i);
      _selected = null;
    });
  }

  void _undoLast() {
    if (_undo.isEmpty) return;
    setState(() {
      _wps
        ..clear()
        ..addAll(_undo.removeLast());
      _selected = null;
    });
  }

  void _clearAll() {
    if (_wps.isEmpty) return;
    _snapshot();
    setState(() {
      _wps.clear();
      _selected = null;
    });
    _toast('Mission cleared - tap undo to restore', GcsUi.muted);
  }

  /// Screen position (global) -> map coordinate.
  LatLng? _globalToLatLng(Offset global) {
    final box = _mapKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !_mapReady) return null;
    final local = box.globalToLocal(global);
    return _map.camera.pointToLatLng(math.Point(local.dx, local.dy));
  }

  void _fitMission() {
    final pts = [
      ..._wps.map((w) => w.pos),
      if (_start != null) _start!,
    ];
    if (pts.isEmpty || !_mapReady) return;
    if (pts.length == 1) {
      _map.move(pts.first, 17);
      return;
    }
    _map.fitCamera(CameraFit.coordinates(
      coordinates: pts,
      padding: const EdgeInsets.fromLTRB(90, 120, 360, 100),
      maxZoom: 18,
    ));
  }

  // ── drone transfer ───────────────────────────────────────
  Future<void> _upload() async {
    if (_wps.isEmpty) {
      _toast('Add waypoints first: tap the map', GcsUi.warn);
      return;
    }
    if (!widget.bluetooth.isConnected) {
      _toast('Drone not connected', GcsUi.danger);
      return;
    }
    setState(() {
      _uploading = true;
      _upSent = 0;
      _upTotal = 0;
    });
    final home = _start;
    final err = await widget.bluetooth.uploadMission(
      waypoints: _wps
          .map((w) => {
                'lat': w.pos.latitude,
                'lon': w.pos.longitude,
                'alt': w.alt,
              })
          .toList(),
      takeoffAlt: _takeoffAlt,
      endAction: switch (_end) {
        _EndAction.rtl => 'RTL',
        _EndAction.land => 'LAND',
        _EndAction.hover => 'NONE',
      },
      homeLat: home?.latitude ?? 0,
      homeLon: home?.longitude ?? 0,
      onProgress: (sent, total) {
        if (mounted) {
          setState(() {
            _upSent = sent;
            _upTotal = total;
          });
        }
      },
    );
    if (!mounted) return;
    setState(() => _uploading = false);
    if (err == null) {
      _toast('Mission uploaded: ${_wps.length} waypoints confirmed by the drone',
          GcsUi.ok);
    } else {
      _toast('Upload failed: $err', GcsUi.danger);
    }
  }

  Future<void> _download() async {
    if (!widget.bluetooth.isConnected) {
      _toast('Drone not connected', GcsUi.danger);
      return;
    }
    setState(() => _downloading = true);
    final items = await widget.bluetooth.downloadMission();
    if (!mounted) return;
    setState(() => _downloading = false);
    if (items == null) {
      _toast('Could not read the mission from the drone (timed out)',
          GcsUi.danger);
      return;
    }
    final wps = <_Wp>[];
    var end = _EndAction.hover;
    double? takeoff;
    int skipped = 0;
    for (final it in items) {
      final seq = (it['seq'] as double).toInt();
      if (seq == 0) continue; // home
      final cmd = ((it['cmd'] as double?) ?? 16).toInt();
      final lat = it['lat'] as double, lon = it['lon'] as double;
      final alt = (it['alt'] as double);
      switch (cmd) {
        case 16: // NAV_WAYPOINT
          if (lat != 0 || lon != 0) wps.add(_Wp(LatLng(lat, lon), alt));
        case 22: // NAV_TAKEOFF
          takeoff = alt;
        case 20: // RETURN_TO_LAUNCH
          end = _EndAction.rtl;
        case 21: // LAND
          end = _EndAction.land;
        default:
          skipped++;
      }
    }
    _snapshot();
    setState(() {
      _wps
        ..clear()
        ..addAll(wps);
      if (takeoff != null) _takeoffAlt = takeoff;
      _end = end;
      _selected = null;
    });
    _fitMission();
    _toast(
        wps.isEmpty
            ? 'The drone has no waypoints stored'
            : 'Loaded ${wps.length} waypoints from the drone'
                '${skipped > 0 ? ' ($skipped other items not shown)' : ''}',
        wps.isEmpty ? GcsUi.muted : GcsUi.ok);
  }

  void _toast(String msg, Color color) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        behavior: SnackBarBehavior.floating,
        width: 460,
        backgroundColor: GcsUi.panel,
        content: Row(children: [
          Icon(Icons.circle, size: 10, color: color),
          const SizedBox(width: 10),
          Expanded(
              child: Text(msg, style: const TextStyle(color: Colors.white))),
        ]),
      ));
  }

  // ── build ────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: GcsUi.bg,
      body: Stack(children: [
        Positioned.fill(child: _buildMap()),
        const Positioned.fill(
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0xB3000000), Color(0x00000000)],
                  stops: [0, 0.2],
                ),
              ),
            ),
          ),
        ),
        Positioned(top: 0, left: 0, right: 0, child: _buildTopBar()),
        if (_uploading)
          Positioned(top: 70, left: 0, right: 330, child: _buildProgress()),
        Positioned(
          top: 70,
          right: 12,
          bottom: 12,
          width: 310,
          child: _buildPlanPanel(),
        ),
        Positioned(left: 12, bottom: 12, child: _buildHint()),
        Positioned(
          left: 12,
          top: 0,
          bottom: 0,
          child: Center(child: _buildMapControls()),
        ),
      ]),
    );
  }

  Widget _buildMap() {
    final start = _start;
    final pts = _wps.map((w) => w.pos).toList();
    return FlutterMap(
      key: _mapKey,
      mapController: _map,
      options: MapOptions(
        initialCenter: _initialCenter,
        initialZoom: 17,
        backgroundColor: GcsUi.bg,
        interactionOptions: const InteractionOptions(
          flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
        ),
        onMapReady: () {
          _mapReady = true;
          if (_wps.isNotEmpty) _fitMission();
        },
        onTap: (_, p) => _addWp(p),
      ),
      children: [
        TileLayer(
          urlTemplate: _satellite ? GcsUi.satelliteTiles : GcsUi.streetTiles,
          userAgentPackageName: 'com.kdam.gcs',
          maxNativeZoom: 19,
        ),
        PolylineLayer(polylines: [
          // start -> first waypoint (takeoff leg)
          if (start != null && pts.isNotEmpty)
            Polyline(
              points: [start, pts.first],
              color: Colors.white70,
              strokeWidth: 2,
              pattern: StrokePattern.dashed(segments: const [8, 6]),
            ),
          // the route
          if (pts.length > 1)
            Polyline(
              points: pts,
              color: GcsUi.accent,
              strokeWidth: 3.5,
              borderColor: Colors.black54,
              borderStrokeWidth: 2,
            ),
          // return leg
          if (_end == _EndAction.rtl && start != null && pts.isNotEmpty)
            Polyline(
              points: [pts.last, start],
              color: GcsUi.ok,
              strokeWidth: 2,
              pattern: StrokePattern.dashed(segments: const [8, 6]),
            ),
        ]),
        // distance labels on each leg
        MarkerLayer(markers: [
          for (int i = 1; i < pts.length; i++)
            Marker(
              point: LatLng((pts[i - 1].latitude + pts[i].latitude) / 2,
                  (pts[i - 1].longitude + pts[i].longitude) / 2),
              width: 70,
              height: 22,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: const Color(0xCC000000),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(_fmtDist(_segLen(pts[i - 1], pts[i])),
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600)),
                  ),
                ),
              ),
            ),
        ]),
        MarkerLayer(markers: [
          if (_s?.home != null)
            Marker(
                point: _s!.home!,
                width: 34,
                height: 34,
                child: const HomeMarker()),
          if (_s?.position != null)
            Marker(
              point: _s!.position!,
              width: 50,
              height: 50,
              child: Transform.rotate(
                angle: _s!.heading * math.pi / 180,
                child: const DroneMarker(),
              ),
            ),
          if (_myLocation != null)
            Marker(
              point: _myLocation!,
              width: 18,
              height: 18,
              child: Container(
                decoration: BoxDecoration(
                  color: const Color(0xFF4C8DFF),
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 3),
                ),
              ),
            ),
          for (int i = 0; i < _wps.length; i++) _wpMarker(i),
        ]),
        GcsUi.mapAttribution(satellite: _satellite),
      ],
    );
  }

  Marker _wpMarker(int i) {
    final w = _wps[i];
    final sel = i == _selected;
    return Marker(
      point: w.pos,
      width: 64,
      height: 64,
      child: GestureDetector(
        onTap: () => setState(() => _selected = sel ? null : i),
        onLongPressStart: (_) {
          _snapshot();
          setState(() => _selected = i);
        },
        onLongPressMoveUpdate: (d) {
          final p = _globalToLatLng(d.globalPosition);
          if (p != null) setState(() => w.pos = p);
        },
        child: Stack(alignment: Alignment.center, children: [
          if (sel)
            Container(
              width: 46,
              height: 46,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: GcsUi.accent.withValues(alpha: 0.25),
                border: Border.all(color: GcsUi.accent, width: 2),
              ),
            ),
          Container(
            width: 30,
            height: 30,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: sel ? GcsUi.accent : Colors.white,
              shape: BoxShape.circle,
              border: Border.all(
                  color: sel ? Colors.white : GcsUi.accent, width: 2.5),
              boxShadow: const [
                BoxShadow(color: Colors.black54, blurRadius: 6),
              ],
            ),
            child: Text('${i + 1}',
                style: const TextStyle(
                    color: Colors.black,
                    fontWeight: FontWeight.w900,
                    fontSize: 13)),
          ),
          Positioned(
            bottom: 0,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: const Color(0xDD000000),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text('${w.alt.round()} m',
                  style: const TextStyle(
                      color: GcsUi.accent,
                      fontSize: 9.5,
                      fontWeight: FontWeight.w800)),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _stat(String label, String value) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label,
                  style: const TextStyle(
                      color: GcsUi.muted,
                      fontSize: 9.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1)),
              Text(value,
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                      fontFeatures: [FontFeature.tabularFigures()])),
            ]),
      );

  Widget _buildTopBar() {
    final maxAlt = _wps.isEmpty
        ? 0.0
        : _wps.map((w) => w.alt).fold(_takeoffAlt, math.max);
    final connected = widget.bluetooth.isConnected;
    return SafeArea(
      bottom: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 6, 12, 0),
        child: Row(children: [
          GcsRoundButton(Icons.arrow_back, () => Navigator.pop(context)),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: GcsUi.panelBox(),
            child: const Row(children: [
              Icon(Icons.route, color: GcsUi.accent, size: 20),
              SizedBox(width: 8),
              Text('MISSION',
                  style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 1.2)),
            ]),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
            decoration: GcsUi.panelBox(),
            child: Row(children: [
              _stat('WAYPOINTS', '${_wps.length}'),
              _stat('DISTANCE', _fmtDist(_totalDistance)),
              _stat('EST. TIME', '~${_fmtTime(_estTime)}'),
              _stat('MAX ALT', '${maxAlt.round()} m'),
            ]),
          ),
          const Spacer(),
          if (!connected)
            Container(
              margin: const EdgeInsets.only(right: 8),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: GcsUi.panelBox(),
              child: const Row(children: [
                Icon(Icons.wifi_off, color: GcsUi.danger, size: 18),
                SizedBox(width: 6),
                Text('OFFLINE',
                    style: TextStyle(
                        color: GcsUi.danger,
                        fontWeight: FontWeight.w700,
                        fontSize: 12)),
              ]),
            ),
          _downloading
              ? const Padding(
                  padding: EdgeInsets.all(12),
                  child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: GcsUi.accent)),
                )
              : GcsRoundButton(Icons.download, _uploading ? null : _download,
                  tooltip: 'Download mission from drone'),
          const SizedBox(width: 8),
          SizedBox(
            height: 44,
            child: ElevatedButton.icon(
              onPressed: _uploading || _downloading ? null : _upload,
              style: ElevatedButton.styleFrom(
                backgroundColor: GcsUi.accent,
                foregroundColor: Colors.black,
                disabledBackgroundColor: GcsUi.accent.withValues(alpha: 0.4),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14)),
              ),
              icon: const Icon(Icons.upload),
              label: const Text('UPLOAD',
                  style: TextStyle(fontWeight: FontWeight.w800)),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _buildProgress() {
    final frac = _upTotal == 0 ? null : _upSent / _upTotal;
    return Center(
      child: Container(
        width: 360,
        padding: const EdgeInsets.all(14),
        decoration: GcsUi.panelBox(),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Row(children: [
            const Icon(Icons.upload, color: GcsUi.accent, size: 18),
            const SizedBox(width: 8),
            Text(
                _upTotal == 0
                    ? 'Starting upload...'
                    : 'Uploading item $_upSent of $_upTotal',
                style: const TextStyle(
                    color: Colors.white, fontWeight: FontWeight.w600)),
          ]),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: frac,
              minHeight: 6,
              backgroundColor: Colors.white12,
              color: GcsUi.accent,
            ),
          ),
        ]),
      ),
    );
  }

  Widget _buildHint() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: GcsUi.panelBox(radius: 12),
      child: const Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.touch_app, color: GcsUi.muted, size: 16),
        SizedBox(width: 6),
        Text('Tap map to add a waypoint  ·  Long-press a waypoint to drag it',
            style: TextStyle(color: Colors.white70, fontSize: 12)),
      ]),
    );
  }

  Widget _buildMapControls() {
    return Column(mainAxisSize: MainAxisSize.min, children: [
      GcsRoundButton(Icons.fit_screen, _fitMission, tooltip: 'Show whole mission'),
      const SizedBox(height: 10),
      GcsRoundButton(Icons.flight, () {
        final p = _s?.position;
        if (p != null && _mapReady) _map.move(p, _map.camera.zoom);
      }, tooltip: 'Go to drone'),
      const SizedBox(height: 10),
      GcsRoundButton(Icons.my_location, () {
        if (_myLocation != null && _mapReady) {
          _map.move(_myLocation!, _map.camera.zoom);
        } else {
          _getMyLocation();
        }
      }, tooltip: 'My location'),
      const SizedBox(height: 10),
      GcsRoundButton(_satellite ? Icons.map_outlined : Icons.satellite_alt,
          () => setState(() => _satellite = !_satellite),
          tooltip: 'Map type'),
    ]);
  }

  // ── right panel ──────────────────────────────────────────
  Widget _buildPlanPanel() {
    return Container(
      decoration: GcsUi.panelBox(radius: 18),
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 6, 4),
          child: Row(children: [
            const Text('MISSION PLAN',
                style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 1.2)),
            const Spacer(),
            IconButton(
              tooltip: 'Undo',
              onPressed: _undo.isEmpty ? null : _undoLast,
              icon: Icon(Icons.undo,
                  color: _undo.isEmpty ? Colors.white24 : Colors.white),
            ),
            IconButton(
              tooltip: 'Clear all',
              onPressed: _wps.isEmpty ? null : _clearAll,
              icon: Icon(Icons.delete_sweep_outlined,
                  color: _wps.isEmpty ? Colors.white24 : GcsUi.danger),
            ),
          ]),
        ),
        _altRow('New waypoint altitude', _newWpAlt,
            (v) => setState(() => _newWpAlt = v)),
        const Divider(color: GcsUi.stroke, height: 16),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
            children: [
              _itemCard(
                leading: const Icon(Icons.flight_takeoff,
                    color: GcsUi.ok, size: 20),
                title: 'Takeoff',
                subtitle: 'Climb to ${_takeoffAlt.round()} m',
                expanded: _altEditor(_takeoffAlt,
                    (v) => setState(() => _takeoffAlt = v)),
              ),
              if (_wps.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Column(children: [
                    Icon(Icons.add_location_alt_outlined,
                        color: GcsUi.muted, size: 32),
                    SizedBox(height: 8),
                    Text('Tap the map to add waypoints',
                        style: TextStyle(color: GcsUi.muted)),
                  ]),
                ),
              for (int i = 0; i < _wps.length; i++) _wpCard(i),
              const SizedBox(height: 6),
              _endCard(),
            ],
          ),
        ),
      ]),
    );
  }

  Widget _altRow(String label, double value, ValueChanged<double> onChanged) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(children: [
        Text(label, style: const TextStyle(color: GcsUi.muted, fontSize: 12)),
        const Spacer(),
        _stepper(value, onChanged),
      ]),
    );
  }

  Widget _stepper(double value, ValueChanged<double> onChanged) {
    Widget btn(IconData icon, double delta) => InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => onChanged((value + delta).clamp(2, 120)),
          child: Container(
            width: 30,
            height: 30,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(icon, color: Colors.white, size: 16),
          ),
        );
    return Row(children: [
      btn(Icons.remove, -5),
      SizedBox(
        width: 56,
        child: Text('${value.round()} m',
            textAlign: TextAlign.center,
            style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w800,
                fontFeatures: [FontFeature.tabularFigures()])),
      ),
      btn(Icons.add, 5),
    ]);
  }

  Widget _altEditor(double value, ValueChanged<double> onChanged) {
    return Row(children: [
      Expanded(
        child: SliderTheme(
          data: SliderTheme.of(context).copyWith(
            activeTrackColor: GcsUi.accent,
            inactiveTrackColor: Colors.white12,
            thumbColor: Colors.white,
            overlayColor: GcsUi.accent.withValues(alpha: 0.2),
            trackHeight: 3,
          ),
          child: Slider(
            value: value.clamp(2, 120),
            min: 2,
            max: 120,
            onChanged: (v) => onChanged(v.roundToDouble()),
          ),
        ),
      ),
      _stepper(value, onChanged),
    ]);
  }

  Widget _itemCard({
    required Widget leading,
    required String title,
    required String subtitle,
    Widget? expanded,
    bool selected = false,
    VoidCallback? onTap,
    Widget? trailing,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: selected
            ? GcsUi.accent.withValues(alpha: 0.12)
            : Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: selected ? GcsUi.accent : Colors.transparent),
      ),
      child: Column(children: [
        InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
            child: Row(children: [
              leading,
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w700)),
                      Text(subtitle,
                          style: const TextStyle(
                              color: GcsUi.muted, fontSize: 11.5)),
                    ]),
              ),
              if (trailing != null) trailing,
            ]),
          ),
        ),
        if (expanded != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 10, 8),
            child: expanded,
          ),
      ]),
    );
  }

  Widget _wpCard(int i) {
    final w = _wps[i];
    final sel = i == _selected;
    final from = i == 0 ? _start : _wps[i - 1].pos;
    final leg = from == null ? null : _segLen(from, w.pos);
    return _itemCard(
      selected: sel,
      onTap: () {
        setState(() => _selected = sel ? null : i);
        if (!sel && _mapReady) _map.move(w.pos, _map.camera.zoom);
      },
      leading: Container(
        width: 26,
        height: 26,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: sel ? GcsUi.accent : Colors.white,
          shape: BoxShape.circle,
        ),
        child: Text('${i + 1}',
            style: const TextStyle(
                color: Colors.black,
                fontWeight: FontWeight.w900,
                fontSize: 12)),
      ),
      title: 'Waypoint ${i + 1}',
      subtitle:
          '${w.alt.round()} m alt${leg == null ? '' : '  ·  ${_fmtDist(leg)} leg'}',
      trailing: IconButton(
        tooltip: 'Delete',
        onPressed: () => _deleteWp(i),
        icon: const Icon(Icons.close, color: GcsUi.muted, size: 18),
      ),
      expanded: sel
          ? Column(children: [
              _altEditor(w.alt, (v) => setState(() => w.alt = v)),
              Padding(
                padding: const EdgeInsets.only(left: 12, top: 2),
                child: Row(children: [
                  Text(
                      '${w.pos.latitude.toStringAsFixed(6)}, '
                      '${w.pos.longitude.toStringAsFixed(6)}',
                      style: const TextStyle(
                          color: GcsUi.muted,
                          fontSize: 11,
                          fontFeatures: [FontFeature.tabularFigures()])),
                ]),
              ),
            ])
          : null,
    );
  }

  Widget _endCard() {
    Widget opt(_EndAction a, IconData icon, String label) {
      final sel = _end == a;
      return Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => setState(() => _end = a),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(
              color: sel ? GcsUi.accent : Colors.white.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(children: [
              Icon(icon, size: 18, color: sel ? Colors.black : Colors.white),
              const SizedBox(height: 2),
              Text(label,
                  style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: sel ? Colors.black : Colors.white)),
            ]),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('When finished',
            style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        Row(children: [
          opt(_EndAction.rtl, Icons.home_outlined, 'RETURN'),
          const SizedBox(width: 6),
          opt(_EndAction.land, Icons.flight_land, 'LAND'),
          const SizedBox(width: 6),
          opt(_EndAction.hover, Icons.pause_circle_outline, 'HOVER'),
        ]),
      ]),
    );
  }
}
