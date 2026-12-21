import 'dart:async';
import 'package:flutter/material.dart';
import '../widgets/flight/gcs_ui.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import '../services/bluetooth_service.dart';

class GeofenceScreen extends StatefulWidget {
  final BluetoothService bluetooth;
  final double initialLat;
  final double initialLon;
  final ValueNotifier<double> latNotifier;
  final ValueNotifier<double> lonNotifier;

  const GeofenceScreen({
    super.key,
    required this.bluetooth,
    required this.initialLat,
    required this.initialLon,
    required this.latNotifier,
    required this.lonNotifier,
  });

  @override
  State<GeofenceScreen> createState() => _GeofenceScreenState();
}

class _GeofenceScreenState extends State<GeofenceScreen> {
  final MapController _mapController = MapController();
  final List<LatLng> _fencePoints = [];
  late LatLng _droneLocation;
  bool _mapReady = false;
  bool _fenceEnabled = false;
  bool _uploading = false;
  double _maxAltitude = 100.0;
  double _minAltitude = 0.0;

  @override
  void initState() {
    super.initState();
    _droneLocation = LatLng(widget.initialLat, widget.initialLon);
    widget.latNotifier.addListener(_onDroneUpdate);
    widget.lonNotifier.addListener(_onDroneUpdate);
  }

  void _onDroneUpdate() {
    if (!mounted) return;
    setState(() {
      _droneLocation = LatLng(
        widget.latNotifier.value,
        widget.lonNotifier.value,
      );
    });
    if (_fenceEnabled) _checkGeofence();
  }

  // Check if drone is inside geofence
  void _checkGeofence() {
    if (_fencePoints.length < 3) return;
    final inside = _pointInPolygon(_droneLocation, _fencePoints);
    if (!inside) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          backgroundColor: Colors.red,
          content: Text(
            "⚠️ GEOFENCE BREACH — Drone outside boundary!",
            style: TextStyle(
                color: Colors.white, fontWeight: FontWeight.bold),
          ),
          duration: Duration(seconds: 3),
        ),
      );
      // Send RTL on breach
      widget.bluetooth.sendRTL();
    }
  }

  // Point in polygon algorithm
  bool _pointInPolygon(LatLng point, List<LatLng> polygon) {
    bool inside = false;
    int j = polygon.length - 1;
    for (int i = 0; i < polygon.length; i++) {
      if (((polygon[i].longitude > point.longitude) !=
              (polygon[j].longitude > point.longitude)) &&
          (point.latitude <
              (polygon[j].latitude - polygon[i].latitude) *
                      (point.longitude - polygon[i].longitude) /
                      (polygon[j].longitude - polygon[i].longitude) +
                  polygon[i].latitude)) {
        inside = !inside;
      }
      j = i;
    }
    return inside;
  }

  Future<void> _uploadGeofence() async {
    if (_fencePoints.length < 3) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text("Need at least 3 points for geofence"),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    if (!widget.bluetooth.isConnected) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text("Drone not connected"),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    setState(() => _uploading = true);

    // Send geofence as MAVLink fence points
    widget.bluetooth.sendGeofence(
      _fencePoints,
      maxAlt: _maxAltitude,
      minAlt: _minAltitude,
    );

    await Future.delayed(const Duration(milliseconds: 500));
    setState(() {
      _uploading = false;
      _fenceEnabled = true;
    });

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: Colors.green.shade800,
        content: Text(
            "${_fencePoints.length} fence points uploaded"),
      ),
    );
  }

  void _showAltitudeDialog() {
    final maxCtrl = TextEditingController(
        text: _maxAltitude.toStringAsFixed(0));
    final minCtrl = TextEditingController(
        text: _minAltitude.toStringAsFixed(0));

    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: const Color(0xFF0D1421),
        title: const Text("Altitude Limits",
            style: TextStyle(color: Colors.white)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text("Max altitude (m)",
                style: TextStyle(color: Colors.white54)),
            const SizedBox(height: 6),
            TextField(
              controller: maxCtrl,
              keyboardType: TextInputType.number,
              style: const TextStyle(color: Colors.white),
              decoration: InputDecoration(
                filled: true,
                fillColor: const Color(0xFF182335),
                suffixText: "m",
                suffixStyle: const TextStyle(color: Colors.white38),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            const SizedBox(height: 12),
            const Text("Min altitude (m)",
                style: TextStyle(color: Colors.white54)),
            const SizedBox(height: 6),
            TextField(
              controller: minCtrl,
              keyboardType: TextInputType.number,
              style: const TextStyle(color: Colors.white),
              decoration: InputDecoration(
                filled: true,
                fillColor: const Color(0xFF182335),
                suffixText: "m",
                suffixStyle: const TextStyle(color: Colors.white38),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text("Cancel",
                style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.cyanAccent,
              foregroundColor: Colors.black,
            ),
            onPressed: () {
              setState(() {
                _maxAltitude =
                    double.tryParse(maxCtrl.text) ?? 100.0;
                _minAltitude =
                    double.tryParse(minCtrl.text) ?? 0.0;
              });
              Navigator.pop(context);
            },
            child: const Text("Save"),
          ),
        ],
      ),
    );
  }

  bool get _isClosed =>
      _fencePoints.length >= 3 &&
      _fencePoints.first == _fencePoints.last;

  List<LatLng> get _closedFence {
    if (_fencePoints.length < 3) return _fencePoints;
    return [..._fencePoints, _fencePoints.first];
  }

  @override
  void dispose() {
    widget.latNotifier.removeListener(_onDroneUpdate);
    widget.lonNotifier.removeListener(_onDroneUpdate);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final droneInside = _fencePoints.length >= 3
        ? _pointInPolygon(_droneLocation, _fencePoints)
        : true;

    return Scaffold(
      appBar: AppBar(
        title: Text(
            "Geofence (${_fencePoints.length} points)"),
        backgroundColor: const Color(0xFF0D1421),
        foregroundColor: Colors.white,
        actions: [
          // Altitude limits
          IconButton(
            tooltip: "Altitude limits",
            icon: const Icon(Icons.height),
            onPressed: _showAltitudeDialog,
          ),

          // Toggle fence active
          IconButton(
            tooltip: _fenceEnabled
                ? "Fence active"
                : "Fence inactive",
            icon: Icon(
              Icons.fence,
              color: _fenceEnabled
                  ? Colors.greenAccent
                  : Colors.white38,
            ),
            onPressed: () =>
                setState(() => _fenceEnabled = !_fenceEnabled),
          ),

          // Undo
          IconButton(
            tooltip: "Undo",
            icon: const Icon(Icons.undo),
            onPressed: () {
              if (_fencePoints.isEmpty) return;
              setState(() => _fencePoints.removeLast());
            },
          ),

          // Clear
          IconButton(
            tooltip: "Clear fence",
            icon: const Icon(Icons.delete),
            onPressed: () => setState(() {
              _fencePoints.clear();
              _fenceEnabled = false;
            }),
          ),
        ],
      ),
      body: Column(
        children: [

          // Status bar
          Container(
            color: const Color(0xFF0D1421),
            padding: const EdgeInsets.symmetric(
                horizontal: 16, vertical: 8),
            child: Row(
              children: [
                const Icon(Icons.touch_app,
                    color: Colors.white38, size: 14),
                const SizedBox(width: 6),
                const Text(
                  "Tap map to draw geofence",
                  style: TextStyle(
                      color: Colors.white38, fontSize: 12),
                ),
                const Spacer(),

                // Drone inside/outside indicator
                if (_fencePoints.length >= 3)
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: droneInside
                          ? Colors.green.shade900
                          : Colors.red.shade900,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      droneInside ? "INSIDE" : "OUTSIDE",
                      style: TextStyle(
                        color: droneInside
                            ? Colors.greenAccent
                            : Colors.redAccent,
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),

                const SizedBox(width: 8),
                Text(
                  "Alt: ${_minAltitude.toStringAsFixed(0)}"
                  "-${_maxAltitude.toStringAsFixed(0)}m",
                  style: const TextStyle(
                      color: Colors.cyanAccent, fontSize: 11),
                ),
              ],
            ),
          ),

          Expanded(
            child: FlutterMap(
              mapController: _mapController,
              options: MapOptions(
                initialCenter: _droneLocation,
                initialZoom: 15,
                onMapReady: () =>
                    setState(() => _mapReady = true),
                onTap: (_, pos) =>
                    setState(() => _fencePoints.add(pos)),
              ),
              children: [
                TileLayer(
                  urlTemplate:
                      "https://tile.openstreetmap.org/{z}/{x}/{y}.png",
                  userAgentPackageName: "com.kdam.gcs",
                ),

                // Geofence polygon fill
                if (_fencePoints.length >= 3)
                  PolygonLayer(
                    polygons: [
                      Polygon(
                        points: _fencePoints,
                        color: (_fenceEnabled
                                ? Colors.greenAccent
                                : Colors.cyanAccent)
                            .withOpacity(0.1),
                        borderColor: _fenceEnabled
                            ? Colors.greenAccent
                            : Colors.cyanAccent,
                        borderStrokeWidth: 2.5,
                        isFilled: true,
                      ),
                    ],
                  ),

                // Closing line (last point to first)
                if (_fencePoints.length >= 2)
                  PolylineLayer(
                    polylines: [
                      Polyline(
                        points: _closedFence,
                        color: Colors.cyanAccent.withOpacity(0.6),
                        strokeWidth: 2,
                        pattern: StrokePattern.dashed(
                            segments: [6, 4]),
                      ),
                    ],
                  ),

                // Fence point markers
                MarkerLayer(
                  markers: _fencePoints.asMap().entries.map((e) {
                    final index = e.key;
                    final point = e.value;
                    return Marker(
                      point: point,
                      width: 28,
                      height: 28,
                      child: GestureDetector(
                        onTap: () => setState(
                            () => _fencePoints.removeAt(index)),
                        child: Container(
                          decoration: BoxDecoration(
                            color: index == 0
                                ? Colors.greenAccent
                                : Colors.cyanAccent,
                            shape: BoxShape.circle,
                            border: Border.all(
                                color: Colors.white, width: 1.5),
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            "${index + 1}",
                            style: const TextStyle(
                              color: Colors.black,
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                    );
                  }).toList(),
                ),

                // Drone marker
                MarkerLayer(
                  markers: [
                    Marker(
                      point: _droneLocation,
                      width: 46,
                      height: 46,
                      child: Container(
                        decoration: BoxDecoration(
                          color: droneInside
                              ? Colors.green.shade700
                              : Colors.red.shade700,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: droneInside
                                ? Colors.greenAccent
                                : Colors.redAccent,
                            width: 2,
                          ),
                        ),
                        child: const Icon(
                          Icons.airplanemode_active,
                          color: Colors.white,
                          size: 24,
                        ),
                      ),
                    ),
                  ],
                ),
                GcsUi.mapAttribution(satellite: false),
              ],
            ),
          ),

          // Bottom bar
          Container(
            color: const Color(0xFF0D1421),
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                // Center on drone
                IconButton(
                  icon: const Icon(Icons.my_location,
                      color: Colors.white54),
                  onPressed: () {
                    if (_mapReady) {
                      _mapController.move(_droneLocation, 16);
                    }
                  },
                ),

                const SizedBox(width: 8),

                // Drone coords
                Expanded(
                  child: Text(
                    "LAT ${_droneLocation.latitude.toStringAsFixed(5)}"
                    "  LON ${_droneLocation.longitude.toStringAsFixed(5)}",
                    style: const TextStyle(
                      color: Colors.white38,
                      fontSize: 11,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),

                // Upload button
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: _fencePoints.length < 3
                        ? Colors.grey.shade800
                        : Colors.cyanAccent,
                    foregroundColor: Colors.black,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 10),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed:
                      _fencePoints.length < 3 || _uploading
                          ? null
                          : _uploadGeofence,
                  icon: _uploading
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.black,
                          ),
                        )
                      : const Icon(Icons.upload, size: 16),
                  label: Text(
                      _uploading ? "Uploading..." : "Upload"),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}