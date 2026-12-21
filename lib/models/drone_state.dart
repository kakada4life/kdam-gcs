import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';
import '../utils/vehicle_modes.dart';

/// One FC status message (STATUSTEXT), e.g. "PreArm: Compass not calibrated".
class FcMessage {
  final String text;
  final int severity; // 0-3 error, 4 warning, 5-7 info
  final DateTime time;
  FcMessage(this.text, this.severity) : time = DateTime.now();
  bool get isError => severity <= 3;
  bool get isWarning => severity == 4;
}

/// Everything the flight screen shows, fed by MAVLink messages.
/// Messages arrive ~100/s; listeners are notified at most ~15 times a second
/// so the UI stays smooth.
class DroneState extends ChangeNotifier {
  bool connected = false;
  bool armed = false;
  String mode = '---';

  // What we are connected to (HEARTBEAT + AUTOPILOT_VERSION)
  int vehicleType = 2; // MAV_TYPE, 2 = quadrotor
  int autopilot = 3; // 3 = ArduPilot, 12 = PX4
  int? fwVersion; // flight_sw_version: major<<24 | minor<<16 | patch<<8 | type
  int? boardId; // APJ board id (board_version >> 16)
  VehicleKind get kind => VehicleModes.kindOf(vehicleType);
  bool get isArduPilot => autopilot == 3;
  bool get isCopter => kind == VehicleKind.copter;
  /// this project's own H743 board (hwdef APJ_BOARD_ID 1001)
  bool get isCustomH743 => boardId == 1001;
  String get firmwareLabel {
    final base = isArduPilot ? VehicleModes.label(kind) : 'Not ArduPilot (autopilot $autopilot)';
    final v = fwVersion;
    if (v == null) return base;
    const types = {0: '-dev', 64: '-alpha', 128: '-beta', 192: '-rc', 255: ''};
    return '$base ${v >> 24}.${(v >> 16) & 255}.${(v >> 8) & 255}${types[v & 255] ?? ''}';
  }

  double roll = 0, pitch = 0, yaw = 0; // degrees
  double heading = 0; // degrees 0-360
  double relAlt = 0; // m above home
  double groundSpeed = 0; // m/s
  double climb = 0; // m/s
  int throttle = 0; // %

  double voltage = 0;
  double? current; // A
  double? batteryPct; // from FC, if its battery monitor reports it

  int satellites = 0;
  int fixType = 0;
  double hdop = 99;

  // MAV_SYS_STATUS_SENSOR bitmasks (gyro 1, accel 2, mag 4, baro 8, GPS 32, ...)
  int sensorsPresent = 0, sensorsEnabled = 0, sensorsHealth = 0;

  // Radio link quality (RADIO_STATUS from the LoRa ground unit / SiK radio)
  double? radioRssi, radioRemRssi; // dBm
  int radioTxbuf = 100;
  DateTime? radioSeen;
  bool get hasRadio =>
      radioSeen != null && DateTime.now().difference(radioSeen!).inSeconds < 5;

  /// present+enabled sensor bit: null = not fitted, true = healthy, false = unhealthy
  bool? sensorOk(int bit) {
    if (sensorsPresent & bit == 0) return null;
    return sensorsHealth & bit != 0;
  }

  // RC input (RC_CHANNELS): raw PWM per channel, 0 = no data
  List<int> rc = List.filled(18, 0);
  int rcCount = 0;
  int? rcRssi; // 0-254
  DateTime? rcSeen;
  bool get hasRc => rcSeen != null && DateTime.now().difference(rcSeen!).inSeconds < 3;

  // Vibration (VIBRATION, m/s/s) and accelerometer clipping counts
  double vibeX = 0, vibeY = 0, vibeZ = 0;
  List<int> clipping = [0, 0, 0];
  DateTime? vibeSeen;
  DateTime? lastClip; // when a clipping counter last went up
  /// last ~2 minutes of vibration (x, y, z), one sample per message
  final List<List<double>> vibeHistory = [];
  bool get hasVibe => vibeSeen != null && DateTime.now().difference(vibeSeen!).inSeconds < 5;
  double get vibeMax => [vibeX, vibeY, vibeZ].reduce((a, b) => a > b ? a : b);
  bool get clippingRecently => lastClip != null && DateTime.now().difference(lastClip!).inSeconds < 10;
  /// 0 good (<15), 1 watch (15-30), 2 bad (>30 or clipping)
  int get vibeLevel => clippingRecently || vibeMax > 30 ? 2 : (vibeMax > 15 ? 1 : 0);

  // EKF_STATUS_REPORT: variances (<0.5 good, 0.5-0.8 warn, >0.8 bad) and flags
  double ekfVel = 0, ekfPosH = 0, ekfPosV = 0, ekfCompass = 0, ekfTerrain = 0;
  int ekfFlags = 0;
  DateTime? ekfSeen;
  bool get hasEkf => ekfSeen != null && DateTime.now().difference(ekfSeen!).inSeconds < 5;

  LatLng? position;
  LatLng? home;
  final List<LatLng> trail = [];

  DateTime? lastPacket;
  DateTime? armedSince;
  final List<FcMessage> messages = [];

  bool _dirty = false;
  Timer? _tick;

  DroneState() {
    _tick = Timer.periodic(const Duration(milliseconds: 66), (_) {
      if (_dirty) {
        _dirty = false;
        notifyListeners();
      }
    });
  }

  // ── derived values ───────────────────────────────────────
  /// Link is "live" if a packet arrived in the last 2 s.
  bool get linkAlive =>
      connected &&
      lastPacket != null &&
      DateTime.now().difference(lastPacket!).inMilliseconds < 2000;

  /// Battery %: the FC's value if it has one, else estimated from voltage
  /// (cell count guessed from the voltage, 3.5-4.2 V per cell).
  double get batteryPercent {
    if (batteryPct != null) return batteryPct!.clamp(0, 100);
    if (voltage < 1) return 0;
    final cells = (voltage / 4.25).ceil().clamp(1, 12);
    return ((voltage / cells - 3.5) / (4.2 - 3.5) * 100).clamp(0, 100);
  }

  double? get distanceHome {
    if (position == null || home == null) return null;
    return const Distance().as(LengthUnit.Meter, home!, position!);
  }

  String get gpsLabel {
    if (fixType >= 6) return 'RTK';
    if (fixType == 5) return 'RTK F';
    if (fixType == 4) return 'DGPS';
    if (fixType == 3) return '3D';
    if (fixType == 2) return '2D';
    return 'NO FIX';
  }

  String get flightTime {
    if (armedSince == null) return '00:00';
    final d = DateTime.now().difference(armedSince!);
    return '${d.inMinutes.toString().padLeft(2, '0')}:'
        '${(d.inSeconds % 60).toString().padLeft(2, '0')}';
  }

  FcMessage? get latestMessage => messages.isEmpty ? null : messages.first;

  // ── updates ──────────────────────────────────────────────
  void setConnected(bool value) {
    connected = value;
    if (!value) {
      fwVersion = null;
      boardId = null;
    }
    if (!value) lastPacket = null;
    _dirty = true;
    notifyListeners();
  }

  void handle(Map<String, dynamic> d) {
    if (d['event'] == 'disconnected') {
      setConnected(false);
      return;
    }
    lastPacket = DateTime.now();
    switch (d['type']) {
      case 'heartbeat':
        final nowArmed = (d['ARM'] as double? ?? 0) == 1.0;
        if (nowArmed && !armed) {
          armedSince = DateTime.now();
          trail.clear();
          home ??= position; // until the FC sends HOME_POSITION
        }
        if (!nowArmed) armedSince = null;
        armed = nowArmed;
        mode = d['MODE']?.toString() ?? mode;
        vehicleType = d['VTYPE'] as int? ?? vehicleType;
        autopilot = d['AUTOPILOT'] as int? ?? autopilot;
        break;
      case 'sys_status':
        voltage = _d(d['BAT']) ?? voltage;
        current = _d(d['CURRENT']);
        batteryPct = _d(d['BAT_PCT']);
        sensorsPresent = (d['SENS_PRESENT'] as int?) ?? sensorsPresent;
        sensorsEnabled = (d['SENS_ENABLED'] as int?) ?? sensorsEnabled;
        sensorsHealth = (d['SENS_HEALTH'] as int?) ?? sensorsHealth;
        break;
      case 'rc_channels':
        rc = List<int>.from(d['chans'] as List);
        rcCount = d['count'] as int;
        final r = d['rssi'] as int;
        rcRssi = r == 255 ? null : r;
        rcSeen = DateTime.now();
        break;
      case 'autopilot_version':
        fwVersion = d['fw'] as int;
        boardId = (d['board'] as int) >> 16;
        break;
      case 'vibration':
        vibeX = (d['x'] as double);
        vibeY = (d['y'] as double);
        vibeZ = (d['z'] as double);
        final clip = List<int>.from(d['clip'] as List);
        if (vibeSeen != null) {
          for (int i = 0; i < 3; i++) {
            if (clip[i] > clipping[i]) lastClip = DateTime.now();
          }
        }
        clipping = clip;
        vibeSeen = DateTime.now();
        vibeHistory.add([vibeX, vibeY, vibeZ]);
        if (vibeHistory.length > 480) vibeHistory.removeAt(0);
        break;
      case 'ekf_status':
        ekfVel = d['vel'] as double;
        ekfPosH = d['posH'] as double;
        ekfPosV = d['posV'] as double;
        ekfCompass = d['compass'] as double;
        ekfTerrain = d['terrain'] as double;
        ekfFlags = d['flags'] as int;
        ekfSeen = DateTime.now();
        break;
      case 'radio_status':
        // SiK convention: dBm = raw / 1.9 - 127
        radioRssi = (d['rssi'] as int) / 1.9 - 127;
        radioRemRssi = (d['remrssi'] as int) / 1.9 - 127;
        radioTxbuf = d['txbuf'] as int;
        radioSeen = DateTime.now();
        break;
      case 'attitude':
        roll = _d(d['ROLL']) ?? roll;
        pitch = _d(d['PITCH']) ?? pitch;
        yaw = _d(d['YAW']) ?? yaw;
        break;
      case 'vfr_hud':
        groundSpeed = _d(d['SPD']) ?? groundSpeed;
        climb = _d(d['CLIMB']) ?? climb;
        throttle = (_d(d['THROTTLE']) ?? throttle.toDouble()).round();
        break;
      case 'global_position':
        relAlt = _d(d['REL_ALT']) ?? relAlt;
        final h = _d(d['HEADING']);
        if (h != null && h <= 360) heading = h; // 65535 (= 655.35) = unknown
        final lat = (_d(d['lat_raw']) ?? 0) / 1e7;
        final lon = (_d(d['lon_raw']) ?? 0) / 1e7;
        if (lat != 0 && lon != 0) {
          position = LatLng(lat, lon);
          if (armed &&
              (trail.isEmpty ||
                  const Distance().as(LengthUnit.Meter, trail.last, position!) >
                      1.0)) {
            trail.add(position!);
            if (trail.length > 2000) trail.removeAt(0);
          }
        }
        break;
      case 'gps_raw':
        satellites = (_d(d['SAT']) ?? 0).round();
        fixType = (_d(d['FIX']) ?? 0).round();
        hdop = _d(d['HDOP']) ?? hdop;
        break;
      case 'home':
        final lat = _d(d['lat']) ?? 0, lon = _d(d['lon']) ?? 0;
        if (lat != 0 && lon != 0) home = LatLng(lat, lon);
        break;
      case 'statustext':
        final text = d['text']?.toString() ?? '';
        if (text.isNotEmpty) {
          messages.insert(0, FcMessage(text, (_d(d['severity']) ?? 6).round()));
          if (messages.length > 100) messages.removeLast();
        }
        break;
    }
    _dirty = true;
  }

  static double? _d(dynamic v) {
    if (v == null) return null;
    if (v is num) return v.toDouble();
    return double.tryParse(v.toString());
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }
}
