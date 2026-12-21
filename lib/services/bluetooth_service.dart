import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import '../utils/vehicle_modes.dart';
import 'package:latlong2/latlong.dart';
import '../utils/mavlink_parser.dart';
import 'win_serial.dart';
import 'linux_rfcomm.dart';

/// Drone link over WiFi/UDP through the ESP32-C3 "DroneLink" bridge
/// (~/Documents/drone_link_esp32c3). The class keeps its old name so the
/// screens don't need changes; it no longer uses Bluetooth Classic.
class BluetoothService {
  // ESP32-C3 soft-AP. Override for testing: --dart-define=DRONE_HOST=127.0.0.1
  static const String defaultHost =
      String.fromEnvironment('DRONE_HOST', defaultValue: '192.168.4.1');
  static const int bridgePort = 14555; // bridge listens here
  static const int localPort = 14550; // we listen here (same as QGC)

  RawDatagramSocket? _socket;
  Socket? _tcp; // MAVLink over TCP (SITL tcp:5760, WiFi bridges in TCP mode)
  StreamSubscription<Uint8List>? _tcpSub;

  // The vehicle we talk to: learned from the first vehicle HEARTBEAT, so any
  // ArduPilot FC works whatever its SYSID_THISMAV. Commands go to tSys/tComp
  // and messages from other systems (other drones, gimbals...) are ignored.
  int tSys = 1, tComp = 1;
  bool _locked = false;
  VehicleKind kind = VehicleKind.copter;
  int autopilot = 3; // MAV_AUTOPILOT_ARDUPILOTMEGA

  // USB serial transport (Linux desktop): LoRa ground unit or FC on USB.
  RandomAccessFile? _serialOut;
  WinSerial? _win; // Windows COM port
  LinuxRfcomm? _bt; // Linux Bluetooth serial (SPP), no rfcomm bind needed
  StreamSubscription<List<int>>? _serialSub;
  String _linkName = '';
  InternetAddress? _remoteAddr;
  int _remotePort = bridgePort;
  bool _gotData = false;
  Timer? _linkWatchdog;
  DateTime _lastRx = DateTime.fromMillisecondsSinceEpoch(0);
  late MavLinkStreamParser _mav;
  Timer? _heartbeatTimer;

  final StreamController<Map<String, dynamic>> _telemetryController =
      StreamController.broadcast();

  Stream<Map<String, dynamic>> get telemetryStream =>
      _telemetryController.stream;

  // ── Mission upload state ─────────────────────────────────
  Completer<String?>? _missionCompleter;
  List<Map<String, dynamic>>? _pendingWaypoints;
  StreamSubscription? _missionSub;

  /// Human-readable link, e.g. "USB /dev/ttyACM1" or "WiFi 192.168.4.1".
  String get linkName => _linkName;

  /// Serial ports that could carry MAVLink (desktop only).
  /// Linux: /dev/ttyACM*, /dev/ttyUSB*, /dev/rfcomm*, plus (with
  /// [includeBluetooth]) paired Bluetooth serial devices as "bt:MAC".
  /// Windows: COMn from the registry (Bluetooth SPP devices are COM ports there).
  static Future<List<String>> serialPorts({bool includeBluetooth = false}) async {
    if (Platform.isWindows) return WinSerial.ports();
    if (!Platform.isLinux) return [];
    List<String> tty;
    try {
      tty = Directory('/dev')
          .listSync()
          .map((e) => e.path)
          .where((p) =>
              p.startsWith('/dev/ttyACM') ||
              p.startsWith('/dev/ttyUSB') ||
              (includeBluetooth && p.startsWith('/dev/rfcomm')))
          .toList()
        ..sort();
    } catch (_) {
      tty = [];
    }
    if (includeBluetooth) tty.addAll(await LinuxRfcomm.paired());
    return tty;
  }

  static bool get isDesktop =>
      Platform.isLinux || Platform.isWindows || Platform.isMacOS;

  /// Automatic connection.
  ///
  /// Desktop: USB serial ports ONLY. No network socket is opened, so USB
  /// users never get a firewall prompt (Windows Defender asks as soon as an
  /// app listens on the network). WiFi UDP / TCP are opened only when the user
  /// picks them ([connect], [connectTcp]).
  /// Mobile: WiFi UDP, the only link there.
  Future<bool> connectAuto() async {
    // dev builds with --dart-define=DRONE_HOST=... try that host first (simulator)
    if (const bool.hasEnvironment('DRONE_HOST') && await connect()) return true;
    if (!isDesktop) return connect();
    for (final port in await serialPorts()) {
      // Bluetooth virtual COM ports can block for seconds on open; they stay
      // selectable in the connection menu but are skipped here.
      if (WinSerial.bluetoothPorts.contains(port)) continue;
      // USB-native boards (ttyACM) ignore the baud rate; USB-serial adapters
      // and SiK radios (ttyUSB) are usually 57600, sometimes 115200.
      // Windows can't tell them apart (all COMn), so it tries both.
      final both = port.contains('ttyUSB') || Platform.isWindows;
      for (final baud in both ? const [115200, 57600] : const [115200]) {
        if (await connectSerial(port, baud: baud)) return true;
      }
    }
    return false;
  }

  /// MAVLink over TCP (client): SITL "tcp:5760", ESP bridges in TCP mode...
  /// Only an outgoing connection, so no firewall prompt.
  Future<bool> connectTcp(String host, int port) async {
    disconnect();
    try {
      _gotData = false;
      _mav = MavLinkStreamParser(onMessage: (msg) {
        _gotData = true;
        _deliver(msg);
      });
      final sock = await Socket.connect(host, port, timeout: const Duration(seconds: 3));
      sock.setOption(SocketOption.tcpNoDelay, true);
      _tcp = sock;
      _tcpSub = sock.listen(
        (chunk) {
          _lastRx = DateTime.now();
          _onDataReceived(chunk);
        },
        onError: (_) => _linkLost(),
        onDone: () {
          if (identical(_tcp, sock)) _linkLost();
        },
        cancelOnError: true,
      );
      _linkName = 'TCP $host:$port';
      _startHeartbeat();
      for (int i = 0; i < 50 && !_gotData; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      if (!_gotData) {
        disconnect();
        return false;
      }
      _startSession();
      return true;
    } catch (e) {
      print("TCP $host:$port: $e");
      disconnect();
      return false;
    }
  }

  /// Opens a USB serial port (LoRa ground unit, FC on USB, SiK radio...).
  /// Returns true once a MAVLink message is decoded (within 3 s).
  Future<bool> connectSerial(String path, {int baud = 115200}) async {
    disconnect();
    if (Platform.isWindows) return _connectWin(path, baud);
    if (LinuxRfcomm.isBtPort(path)) return _connectBt(path);
    try {
      // raw 8N1, no echo, no line editing, keep DTR on close (no board reset)
      final r = await Process.run(
          'stty', ['-F', path, '$baud', 'raw', '-echo', '-hupcl', 'cs8', '-cstopb', '-parenb']);
      if (r.exitCode != 0) return false;
      _gotData = false;
      _mav = MavLinkStreamParser(onMessage: (msg) {
        _gotData = true;
        _deliver(msg);
      });
      final f = File(path);
      _serialOut = await f.open(mode: FileMode.writeOnly); // (append mode seeks: illegal on a tty)
      _serialSub = f.openRead().listen(
        (chunk) {
          _lastRx = DateTime.now();
          _onDataReceived(Uint8List.fromList(chunk));
        },
        onError: (_) => _linkLost(),
        onDone: _linkLost,
        cancelOnError: true,
      );
      _linkName = path.contains('ttyUSB') ? 'USB $path @$baud' : 'USB $path';
      _startHeartbeat();
      for (int i = 0; i < 30 && !_gotData; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      if (!_gotData) {
        disconnect();
        return false;
      }
      _startSession();
      return true;
    } catch (e) {
      print("serial $path: $e");
      disconnect();
      return false;
    }
  }

  Future<bool> _connectBt(String port) async {
    try {
      _gotData = false;
      _mav = MavLinkStreamParser(onMessage: (msg) {
        _gotData = true;
        _deliver(msg);
      });
      final b = await LinuxRfcomm.open(port);
      _bt = b;
      b.stream.listen(
        (chunk) {
          _lastRx = DateTime.now();
          _onDataReceived(chunk);
        },
        onDone: () {
          if (identical(_bt, b)) _linkLost();
        },
      );
      _linkName = 'Bluetooth ${LinuxRfcomm.names[port] ?? port.substring(3)}';
      _startHeartbeat();
      for (int i = 0; i < 50 && !_gotData; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      if (!_gotData) {
        disconnect();
        return false;
      }
      _startSession();
      return true;
    } catch (e) {
      print("bluetooth $port: $e");
      disconnect();
      return false;
    }
  }

  Future<bool> _connectWin(String com, int baud) async {
    try {
      _gotData = false;
      _mav = MavLinkStreamParser(onMessage: (msg) {
        _gotData = true;
        _deliver(msg);
      });
      final w = await WinSerial.open(com, baud);
      _win = w;
      w.stream.listen(
        (chunk) {
          _lastRx = DateTime.now();
          _onDataReceived(chunk);
        },
        onDone: () {
          if (identical(_win, w)) _linkLost();
        },
      );
      _linkName = 'USB $com @$baud';
      _startHeartbeat();
      for (int i = 0; i < 30 && !_gotData; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      if (!_gotData) {
        disconnect();
        return false;
      }
      _startSession();
      return true;
    } catch (e) {
      print("serial $com: $e");
      disconnect();
      return false;
    }
  }

  void _linkLost() {
    if (!isConnected) return;
    _telemetryController.add({'event': 'disconnected'});
    disconnect();
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      sendHeartbeat();
    });
    sendHeartbeat(); // lets the bridge learn our address right away
  }

  void _startSession() {
    // Report a lost link if nothing arrives for 5 s.
    _lastRx = DateTime.now();
    _linkWatchdog = Timer.periodic(const Duration(seconds: 1), (_) {
      if (DateTime.now().difference(_lastRx).inSeconds >= 5) _linkLost();
    });
    requestDataStreams();
  }

  /// WiFi / UDP: listens on [listenPort] (14550, like QGC) and talks to
  /// [host] (the DroneLink bridge by default) until the first packet tells us
  /// who is really sending. Returns true once MAVLink arrives (within 5 s).
  ///
  /// This is the only listening socket in the app, and it is opened only
  /// here: on desktop only when the user picks WiFi/UDP. A loopback host
  /// (SITL on this PC) binds 127.0.0.1 only, which needs no firewall rule.
  Future<bool> connect([String host = defaultHost, int listenPort = localPort]) async {
    disconnect();
    try {
      _mav = MavLinkStreamParser(onMessage: _deliver);

      _remoteAddr = InternetAddress(host);
      _remotePort = bridgePort;
      _gotData = false;
      final local = _remoteAddr!.isLoopback
          ? InternetAddress.loopbackIPv4
          : InternetAddress.anyIPv4; // a drone on the network must reach us
      _socket = await RawDatagramSocket.bind(local, listenPort,
          reuseAddress: true);
      _socket!.broadcastEnabled = true;

      _socket!.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          Datagram? d;
          while ((d = _socket?.receive()) != null) {
            // Reply to whoever sends us MAVLink (the bridge).
            if (!_gotData) _linkName = 'UDP ${d!.address.address}';
            _remoteAddr = d!.address;
            _remotePort = d.port;
            _gotData = true;
            _lastRx = DateTime.now();
            _onDataReceived(d.data);
          }
        },
        onError: (e) {
          _telemetryController.add({'event': 'error', 'msg': e.toString()});
        },
      );

      _linkName = 'UDP $host';
      _startHeartbeat();

      // Wait up to 5 s for the drone to answer.
      for (int i = 0; i < 50 && !_gotData; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      if (!_gotData) {
        print("UDP connect: no data from $host - is the phone on DroneLink WiFi and the FC powered?");
        disconnect();
        return false;
      }

      _startSession();
      return true;
    } catch (e) {
      print("UDP connect error: $e");
      disconnect();
      return false;
    }
  }

  void _write(Uint8List bytes) {
    final bt = _bt;
    if (bt != null) {
      try {
        bt.write(bytes);
      } catch (_) {
        _linkLost();
      }
      return;
    }
    final w = _win;
    if (w != null) {
      try {
        w.write(bytes);
      } catch (_) {
        _linkLost();
      }
      return;
    }
    final t = _tcp;
    if (t != null) {
      t.add(bytes);
      return;
    }
    final out = _serialOut;
    if (out != null) {
      try {
        out.writeFromSync(bytes);
      } catch (_) {
        _linkLost();
      }
      return;
    }
    final s = _socket;
    final addr = _remoteAddr;
    if (s == null || addr == null) return;
    s.send(bytes, addr, _remotePort);
  }

  void requestDataStreams() {
    // MSG ID 66 = REQUEST_DATA_STREAM. The link is 57600 baud (~5.7 KB/s),
    // so first stop everything, then ask only for what the screens use.
    // ArduPilot groups: 2 EXT_STATUS (SYS_STATUS, GPS_RAW_INT),
    // 6 POSITION (GLOBAL_POSITION_INT), 10 EXTRA1 (ATTITUDE),
    // 11 EXTRA2 (VFR_HUD).
    _requestStream(0, 0, start: false);
    const rates = {2: 2, 6: 5, 10: 15, 11: 5};
    rates.forEach((id, hz) => _requestStream(id, hz));
    // health data for the vibration monitor / voice (asked for directly, so it
    // also works on the LoRa port, which ignores stream requests)
    setMessageRate(241, 2); // VIBRATION
    setMessageRate(193, 1); // EKF_STATUS_REPORT
    // firmware version + board id (MAV_CMD_REQUEST_MESSAGE)
    _sendCommandLong(command: 512, p1: 148);
    requestHome();
  }

  void _requestStream(int streamId, int hz, {bool start = true}) {
    final payload = ByteData(6);
    payload.setUint16(0, hz, Endian.little); // message rate
    payload.setUint8(2, tSys); // target_system
    payload.setUint8(3, tComp); // target_component
    payload.setUint8(4, streamId); // stream ID
    payload.setUint8(5, start ? 1 : 0); // start/stop
    _sendMavlinkV1(66, payload.buffer.asUint8List());
  }

  /// Ask the FC for HOME_POSITION (MAV_CMD_REQUEST_MESSAGE 512, msg 242).
  void requestHome() {
    _sendCommandLong(command: 512, p1: 242);
  }

  void _deliver(Map<String, dynamic> msg) {
    final sys = msg['sys'] as int? ?? 0, comp = msg['comp'] as int? ?? 0;
    if (msg['type'] == 'radio_status') {
      _telemetryController.add(msg); // from the radio itself, any sysid
      return;
    }
    if (msg['type'] == 'heartbeat' && !_locked) {
      final vt = msg['VTYPE'] as int? ?? 0;
      if (VehicleModes.isVehicleType(vt) && sys != 255) {
        tSys = sys;
        tComp = comp;
        kind = VehicleModes.kindOf(vt);
        autopilot = msg['AUTOPILOT'] as int? ?? 3;
        _locked = true;
        print('MAVLink: vehicle sys $sys comp $comp, type $vt (${VehicleModes.label(kind)}), autopilot $autopilot');
        if (isConnected) requestDataStreams(); // in case they went to the default id
      }
    }
    if (_locked) {
      if (sys != tSys) return;
      if (msg['type'] == 'heartbeat' && comp != tComp) return; // gimbal / camera heartbeats
    }
    _telemetryController.add(msg);
  }

  void _onDataReceived(Uint8List data) {
    _mav.feed(data);
  }

  void _sendCommandLong({
    required int command,
    double p1 = 0,
    double p2 = 0,
    double p3 = 0,
    double p4 = 0,
    double p5 = 0,
    double p6 = 0,
    double p7 = 0,
  }) {
    if (!isConnected) return;
    final payload = ByteData(33);
    payload.setFloat32(0, p1, Endian.little);
    payload.setFloat32(4, p2, Endian.little);
    payload.setFloat32(8, p3, Endian.little);
    payload.setFloat32(12, p4, Endian.little);
    payload.setFloat32(16, p5, Endian.little);
    payload.setFloat32(20, p6, Endian.little);
    payload.setFloat32(24, p7, Endian.little);
    payload.setUint16(28, command, Endian.little);
    payload.setUint8(30, tSys);
    payload.setUint8(31, tComp);
    payload.setUint8(32, 0);
    _sendMavlinkV1(76, payload.buffer.asUint8List());
  }

  int _txSeq = 0;

  void _sendMavlinkV1(int msgId, Uint8List payload) {
    if (!isConnected) {
      _telemetryController.add({
        'type': 'debug',
        'msg': 'sendSkipped msgId=$msgId - not connected',
      });
      return;
    }
    final len = payload.length;
    final packet = Uint8List(len + 8);
    packet[0] = 0xFE;
    packet[1] = len;
    packet[2] = _txSeq;
    _txSeq = (_txSeq + 1) & 0xFF;
    packet[3] = 255;
    packet[4] = 190;
    packet[5] = msgId;
    for (int i = 0; i < len; i++) {
      packet[6 + i] = payload[i];
    }
    final crc = _crc16(packet.sublist(1, 6 + len), msgId);
    packet[6 + len] = crc & 0xFF;
    packet[6 + len + 1] = (crc >> 8) & 0xFF;
    _write(packet);
  }

  static const Map<int, int> _crcExtra = {
    0: 50, // HEARTBEAT
    1: 124, // SYS_STATUS
    20: 214, // PARAM_REQUEST_READ
    21: 159, // PARAM_REQUEST_LIST (was 89: wrong, FC dropped every request)
    22: 220, // PARAM_VALUE
    23: 168, // PARAM_SET (was 119: wrong, FC dropped every write)
    24: 24, // GPS_RAW_INT
    30: 39, // ATTITUDE
    33: 104, // GLOBAL_POSITION_INT
    43: 132, // MISSION_REQUEST_LIST
    44: 221, // MISSION_COUNT
    45: 232, // MISSION_CLEAR_ALL
    47: 153, // MISSION_ACK
    51: 196, // MISSION_REQUEST_INT
    66: 148, // REQUEST_DATA_STREAM
    73: 38, // MISSION_ITEM_INT
    74: 20, // VFR_HUD
    76: 152, // COMMAND_LONG
    77: 143, // COMMAND_ACK
    160: 78, // FENCE_POINT
  };

  /// Official MAVLink CRC-16/MCRF4XX implementation (crc_accumulate port).
  int _crc16(Uint8List data, int msgId) {
    int crc = 0xFFFF;

    void accumulate(int b) {
      int tmp = (b ^ (crc & 0xFF)) & 0xFF;
      tmp = (tmp ^ (tmp << 4)) & 0xFF;
      crc = ((crc >> 8) ^ (tmp << 8) ^ (tmp << 3) ^ (tmp >> 4)) & 0xFFFF;
    }

    for (final byte in data) {
      accumulate(byte);
    }

    final extra = _crcExtra[msgId] ?? 0;
    accumulate(extra);

    return crc & 0xFFFF;
  }

  /// Official MAV_MISSION_RESULT codes, in plain English. Anything outside
  /// 0-15 is not a real code at all - almost certainly a corrupted or
  /// misread packet rather than a genuine rejection reason.
  String _missionResultText(int code) {
    const meanings = {
      0: 'Accepted',
      1: 'Generic error / not accepted',
      2: 'Coordinate frame is not supported',
      3: 'Command is not supported',
      4: 'Mission item exceeds storage space',
      5: 'One of the mission items is invalid',
      6: 'param1 has an invalid value',
      7: 'param2 has an invalid value',
      8: 'param3 has an invalid value',
      9: 'param4 has an invalid value',
      10: 'x/param5 has an invalid value',
      11: 'y/param6 has an invalid value',
      12: 'z/param7 has an invalid value',
      13: 'Mission items were received in the wrong sequence',
      14: 'Mission denied (e.g. permission/safety check failed)',
      15: 'Upload was cancelled',
    };
    return meanings[code] ??
        'Unrecognized code - likely a corrupted/misread packet, not a real rejection';
  }

  // ── Vehicle setup helpers ─────────────────────────────────
  /// Generic COMMAND_LONG for the setup screens.
  void sendCommand(int command,
          {double p1 = 0, double p2 = 0, double p3 = 0, double p4 = 0,
           double p5 = 0, double p6 = 0, double p7 = 0}) =>
      _sendCommandLong(command: command, p1: p1, p2: p2, p3: p3, p4: p4, p5: p5, p6: p6, p7: p7);

  /// PARAM_REQUEST_READ by name, or by index when [index] >= 0.
  void sendParamRequestRead(String paramId, {int index = -1}) {
    final payload = ByteData(20);
    payload.setInt16(0, index, Endian.little);
    payload.setUint8(2, tSys);
    payload.setUint8(3, tComp);
    final idBytes = paramId.padRight(16, '\x00').codeUnits;
    for (int i = 0; i < 16; i++) {
      payload.setUint8(4 + i, idBytes[i]);
    }
    _sendMavlinkV1(20, payload.buffer.asUint8List());
  }

  /// MAV_CMD_SET_MESSAGE_INTERVAL: hz > 0 sets a rate, 0 = FC default, -1 = off.
  /// Works even when the port ignores REQUEST_DATA_STREAM (MAVn_OPTIONS bit 2).
  void setMessageRate(int msgId, double hz) => _sendCommandLong(
      command: 511, p1: msgId.toDouble(), p2: hz > 0 ? 1e6 / hz : (hz == 0 ? 0 : -1));

  /// Reboot the flight controller (MAV_CMD_PREFLIGHT_REBOOT_SHUTDOWN).
  void rebootFc() => _sendCommandLong(command: 246, p1: 1);

  /// Spin one motor (1-based, ArduPilot test order A=front-right then clockwise)
  /// at [percent] throttle for [seconds]. PROPS OFF.
  void motorTest(int motor, double percent, double seconds, {int count = 0}) =>
      _sendCommandLong(command: 209, p1: motor.toDouble(), p2: 0, p3: percent,
          p4: seconds, p5: count.toDouble(), p6: 0);

  void sendArm(bool arm) {
    _sendCommandLong(command: 400, p1: arm ? 1.0 : 0.0);
  }

  void sendMode(String modeName) {
    final modeNum = VehicleModes.number(kind, modeName) ?? _modeNumber(modeName);
    _sendCommandLong(command: 176, p1: 1, p2: modeNum.toDouble());
  }

  int _modeNumber(String name) {
    const modes = {
      'STABILIZE': 0,
      'ACRO': 1,
      'ALT_HOLD': 2,
      'AUTO': 3,
      'GUIDED': 4,
      'LOITER': 5,
      'RTL': 6,
      'CIRCLE': 7,
      'LAND': 9,
      'SPORT': 13,
      'POSHOLD': 16,
      'BRAKE': 17,
    };
    return modes[name] ?? 0;
  }

  void sendParamRequestList() {
    final payload = Uint8List(2);
    payload[0] = tSys;
    payload[1] = tComp;
    _sendMavlinkV1(21, payload);
  }

  void sendParamSet(String paramId, double value) {
    final payload = ByteData(23);
    payload.setFloat32(0, value, Endian.little);
    payload.setUint8(4, tSys);
    payload.setUint8(5, tComp);
    final idBytes = paramId.padRight(16, '\x00').codeUnits;
    for (int i = 0; i < 16; i++) {
      payload.setUint8(6 + i, idBytes[i]);
    }
    payload.setUint8(22, 9);
    _sendMavlinkV1(23, payload.buffer.asUint8List());
  }

  void sendHeartbeat() {
    if (!isConnected) return;
    final payload = ByteData(9);
    payload.setUint32(0, 0, Endian.little);
    payload.setUint8(4, 6);
    payload.setUint8(5, 8);
    payload.setUint8(6, 192);
    payload.setUint8(7, 0);
    payload.setUint8(8, 3);
    _sendMavlinkV1(0, payload.buffer.asUint8List());
  }

  Future<void> sendGeofence(List<LatLng> points,
      {double maxAlt = 100.0, double minAlt = 0.0}) async {
    if (!isConnected) return;
    sendParamSet('FENCE_ENABLE', 1);
    await Future.delayed(const Duration(milliseconds: 100));
    sendParamSet('FENCE_TYPE', 2);
    await Future.delayed(const Duration(milliseconds: 100));
    sendParamSet('FENCE_ALT_MAX', maxAlt);
    sendParamSet('FENCE_ALT_MIN', minAlt);
    await Future.delayed(const Duration(milliseconds: 100));
    sendParamSet('FENCE_TOTAL', (points.length + 1).toDouble());
    await Future.delayed(const Duration(milliseconds: 200));
    for (int i = 0; i < points.length; i++) {
      final payload = ByteData(12);
      payload.setFloat32(0, points[i].latitude.toDouble(), Endian.little);
      payload.setFloat32(4, points[i].longitude.toDouble(), Endian.little);
      payload.setUint8(8, i);
      payload.setUint8(9, points.length);
      payload.setUint8(10, tSys);
      payload.setUint8(11, tComp);
      _sendMavlinkV1(160, payload.buffer.asUint8List());
      await Future.delayed(const Duration(milliseconds: 100));
    }
    final payload = ByteData(12);
    payload.setFloat32(0, points.first.latitude.toDouble(), Endian.little);
    payload.setFloat32(4, points.first.longitude.toDouble(), Endian.little);
    payload.setUint8(8, points.length);
    payload.setUint8(9, points.length);
    payload.setUint8(10, tSys);
    payload.setUint8(11, tComp);
    _sendMavlinkV1(160, payload.buffer.asUint8List());
  }

  // ── Waypoint / mission UPLOAD ─────────────────────────────
  //
  // Handshake: we send MISSION_COUNT, the drone requests each item by
  // number (MISSION_REQUEST/MISSION_REQUEST_INT), we answer with
  // MISSION_ITEM_INT, and only after all items are sent does the drone
  // reply with MISSION_ACK. Returns true only on a real
  // MAV_MISSION_ACCEPTED confirmation from the drone - never assumes
  // success just because messages were sent.
  //
  // waypoints: list of {'lat': double, 'lon': double, 'alt': double}
  /// Returns null on success. On failure, returns a human-readable reason
  /// string explaining exactly what happened, so the UI can show it instead
  /// of a generic "failed" message.
  /// Upload a full mission the way ArduPilot expects it:
  ///   #0 home placeholder (ArduPilot overwrites item 0 with home),
  ///   #1 NAV_TAKEOFF to [takeoffAlt],
  ///   waypoints (lat/lon/alt, alt relative to home),
  ///   then the end action: 'RTL', 'LAND' or 'NONE' (hover at last point).
  /// [onProgress] gets (items sent, total). Returns null on success, or why
  /// it failed.
  Future<String?> uploadMission({
    required List<Map<String, dynamic>> waypoints,
    required double takeoffAlt,
    String endAction = 'RTL',
    double homeLat = 0,
    double homeLon = 0,
    void Function(int sent, int total)? onProgress,
  }) async {
    final items = <Map<String, dynamic>>[
      {'lat': homeLat, 'lon': homeLon, 'alt': 0.0, 'cmd': 16, 'frame': 0},
      {'lat': 0.0, 'lon': 0.0, 'alt': takeoffAlt, 'cmd': 22, 'frame': 3},
      ...waypoints,
      if (endAction == 'RTL') {'lat': 0.0, 'lon': 0.0, 'alt': 0.0, 'cmd': 20},
      if (endAction == 'LAND') {'lat': 0.0, 'lon': 0.0, 'alt': 0.0, 'cmd': 21},
    ];
    StreamSubscription? progressSub;
    if (onProgress != null) {
      progressSub = _telemetryController.stream.listen((d) {
        if (d['type'] == 'mission_request') {
          onProgress(((d['seq'] as double).toInt() + 1), items.length);
        }
      });
    }
    try {
      return await sendWaypoints(items);
    } finally {
      await progressSub?.cancel();
    }
  }

  /// Low-level upload: sends exactly these items (item 0 included).
  Future<String?> sendWaypoints(List<Map<String, dynamic>> waypoints) async {
    _telemetryController.add({
      'type': 'debug',
      'msg': 'uploadStart isConnected=$isConnected count=${waypoints.length}',
    });

    if (!isConnected) {
      print("UPLOAD >>> ABORTED - not connected to drone");
      return 'Not connected to drone';
    }
    if (waypoints.isEmpty) {
      print("UPLOAD >>> ABORTED - no waypoints given");
      return 'No waypoints to send';
    }

    await _missionSub?.cancel();
    _missionCompleter?.complete(null);

    _pendingWaypoints = waypoints;
    final completer = Completer<String?>();
    _missionCompleter = completer;

    _missionSub = _telemetryController.stream.listen((data) {
      if (data['type'] == 'mission_request') {
        final seq = (data['seq'] as double).toInt();
        print("UPLOAD >>> drone requested seq=$seq");
        _telemetryController
            .add({'type': 'debug', 'msg': 'droneRequested seq=$seq'});
        if (_pendingWaypoints != null && seq < _pendingWaypoints!.length) {
          _sendMissionItem(seq, _pendingWaypoints![seq]);
          print("UPLOAD >>> sent item seq=$seq");
          _telemetryController
              .add({'type': 'debug', 'msg': 'sentItem seq=$seq'});
        } else {
          print(
              "UPLOAD >>> WARNING seq=$seq out of range (have ${_pendingWaypoints?.length} waypoints) - not responding");
        }
      } else if (data['type'] == 'mission_ack') {
        final ackType = (data['ack_type'] as double).toInt();
        print("UPLOAD >>> mission_ack type=$ackType");
        _telemetryController
            .add({'type': 'debug', 'msg': 'missionAck type=$ackType'});
        if (!completer.isCompleted) {
          if (ackType == 0) {
            completer.complete(null); // success
          } else {
            completer.complete(
                'Drone rejected mission: ${_missionResultText(ackType)} (code $ackType)');
          }
        }
      }
    });

    final countPayload = ByteData(4);
    countPayload.setUint16(0, waypoints.length, Endian.little);
    countPayload.setUint8(2, tSys); // target_system
    countPayload.setUint8(3, tComp); // target_component
    _sendMavlinkV1(44, countPayload.buffer.asUint8List());
    print("UPLOAD >>> sent MISSION_COUNT count=${waypoints.length}");
    _telemetryController.add({
      'type': 'debug',
      'msg':
          'sentMissionCount count=${waypoints.length} (waiting for drone to request items...)',
    });

    String? result;
    try {
      result = await completer.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          _telemetryController.add({
            'type': 'debug',
            'msg': 'uploadTimeout - drone never responded'
          });
          return 'Timed out - drone never responded to MISSION_COUNT';
        },
      );
    } finally {
      await _missionSub?.cancel();
      _missionSub = null;
      _pendingWaypoints = null;
      _missionCompleter = null;
    }
    return result;
  }

  /// One mission item. Keys: lat, lon, alt, and optionally
  /// cmd (MAV_CMD, default 16 = NAV_WAYPOINT), frame (default 3 =
  /// GLOBAL_RELATIVE_ALT), p1 (hold time / pitch), p2 (accept radius).
  void _sendMissionItem(int seq, Map<String, dynamic> wp) {
    final p = ByteData(37);
    p.setFloat32(0, (wp['p1'] as num?)?.toDouble() ?? 0, Endian.little);
    p.setFloat32(4, (wp['p2'] as num?)?.toDouble() ?? 2, Endian.little);
    p.setFloat32(8, 0, Endian.little); // param3 (pass through)
    p.setFloat32(12, 0, Endian.little); // param4 (yaw)
    p.setInt32(16, ((wp['lat'] as num).toDouble() * 1e7).round(), Endian.little);
    p.setInt32(20, ((wp['lon'] as num).toDouble() * 1e7).round(), Endian.little);
    p.setFloat32(24, (wp['alt'] as num).toDouble(), Endian.little);
    p.setUint16(28, seq, Endian.little);
    p.setUint16(30, (wp['cmd'] as int?) ?? 16, Endian.little);
    p.setUint8(32, tSys); // target_system
    p.setUint8(33, tComp); // target_component
    p.setUint8(34, (wp['frame'] as int?) ?? 3);
    p.setUint8(35, 0); // current - always 0 during upload
    p.setUint8(36, 1); // autocontinue
    _sendMavlinkV1(73, p.buffer.asUint8List());
  }


  // ── Waypoint / mission DOWNLOAD ───────────────────────────
  //
  // Handshake: we send MISSION_REQUEST_LIST, the drone replies with
  // MISSION_COUNT (how many it has), then for each seq we send
  // MISSION_REQUEST_INT and the drone answers with MISSION_ITEM_INT. Once
  // we have every item we send MISSION_ACK to close the transfer. Returns
  // null on timeout/failure, or the list of {'seq','lat','lon','alt'} maps
  // in order on success (empty list if the drone has no waypoints stored).
  Future<List<Map<String, dynamic>>?> downloadMission() async {
    if (!isConnected) return null;

    await _missionSub?.cancel();

    final Map<int, Map<String, dynamic>> received = {};
    int? expectedCount;
    final completer = Completer<List<Map<String, dynamic>>?>();

    void finish(List<Map<String, dynamic>>? result) {
      if (!completer.isCompleted) completer.complete(result);
    }

    _missionSub = _telemetryController.stream.listen((data) {
      if (data['type'] == 'mission_count') {
        expectedCount = (data['count'] as double).toInt();
        if (expectedCount == 0) {
          finish([]);
          return;
        }
        _sendMissionRequestInt(0);
      } else if (data['type'] == 'mission_item') {
        final seq = (data['seq'] as double).toInt();
        received[seq] = data;
        if (expectedCount != null && received.length >= expectedCount!) {
          _sendMissionAck(0); // 0 = MAV_MISSION_ACCEPTED, closes the transfer
          final ordered = List.generate(expectedCount!, (i) => received[i]!);
          finish(ordered);
        } else {
          _sendMissionRequestInt(seq + 1);
        }
      }
    });

    final payload = ByteData(2);
    payload.setUint8(0, tSys); // target_system
    payload.setUint8(1, tComp); // target_component
    _sendMavlinkV1(43, payload.buffer.asUint8List());

    List<Map<String, dynamic>>? result;
    try {
      result = await completer.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () => null,
      );
    } finally {
      await _missionSub?.cancel();
      _missionSub = null;
    }
    return result;
  }

  void _sendMissionRequestInt(int seq) {
    final payload = ByteData(4);
    payload.setUint16(0, seq, Endian.little);
    payload.setUint8(2, tSys); // target_system
    payload.setUint8(3, tComp); // target_component
    _sendMavlinkV1(51, payload.buffer.asUint8List());
  }

  void _sendMissionAck(int type) {
    final payload = Uint8List(3);
    payload[0] = tSys; // target_system
    payload[1] = tComp; // target_component
    payload[2] = type; // 0 = MAV_MISSION_ACCEPTED
    _sendMavlinkV1(47, payload);
  }

  void sendRTL() => sendMode('RTL');

  void sendMissionStart() {
    sendMode('AUTO');
    _sendCommandLong(command: 300, p1: 0, p2: 0);
  }

  void send(String command) {
    if (!isConnected) return;
    _write(Uint8List.fromList('$command\n'.codeUnits));
  }

  void disconnect() {
    _locked = false;
    tSys = 1;
    tComp = 1;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _missionSub?.cancel();
    _missionSub = null;
    _linkWatchdog?.cancel();
    _linkWatchdog = null;
    _socket?.close();
    _socket = null;
    _tcpSub?.cancel();
    _tcpSub = null;
    _tcp?.destroy();
    _tcp = null;
    _serialSub?.cancel();
    _serialSub = null;
    try {
      _serialOut?.closeSync();
    } catch (_) {}
    _serialOut = null;
    final w = _win;
    _win = null;
    w?.close();
    final bt = _bt;
    _bt = null;
    bt?.close();
  }

  bool get isConnected =>
      _socket != null || _tcp != null || _serialOut != null || _win != null || _bt != null;

  void dispose() {
    _telemetryController.close();
    disconnect();
  }
}
