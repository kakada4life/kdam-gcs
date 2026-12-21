import 'dart:typed_data';

import 'vehicle_modes.dart';

typedef MavMessageCallback = void Function(Map<String, dynamic> msg);

class MavLinkStreamParser {
  final MavMessageCallback _out;
  final List<int> _buffer = [];
  int _curSys = 0, _curComp = 0; // sender of the packet being decoded

  MavLinkStreamParser({required MavMessageCallback onMessage}) : _out = onMessage;

  /// Every decoded message carries its sender's system / component id.
  void onMessage(Map<String, dynamic> m) {
    m['sys'] = _curSys;
    m['comp'] = _curComp;
    _out(m);
  }

  // Same crc_extra values used by bluetooth_service.dart for sending -
  // reused here to validate incoming packets. Only messages we actually
  // handle (have a case for below) need an entry; anything else is
  // ignored either way since it falls through to default.
  static const Map<int, int> _crcExtra = {
    0: 50, // HEARTBEAT
    1: 124, // SYS_STATUS
    22: 220, // PARAM_VALUE
    24: 24, // GPS_RAW_INT
    30: 39, // ATTITUDE
    33: 104, // GLOBAL_POSITION_INT
    40: 230, // MISSION_REQUEST
    44: 221, // MISSION_COUNT
    47: 153, // MISSION_ACK
    51: 196, // MISSION_REQUEST_INT
    73: 38, // MISSION_ITEM_INT
    65: 118, // RC_CHANNELS
    74: 20, // VFR_HUD
    76: 152, // COMMAND_LONG (FC -> GCS: accel cal "place vehicle" steps)
    77: 143, // COMMAND_ACK
    109: 185, // RADIO_STATUS (LoRa / SiK link quality)
    148: 178, // AUTOPILOT_VERSION
    191: 92, // MAG_CAL_PROGRESS
    193: 71, // EKF_STATUS_REPORT
    241: 90, // VIBRATION
    192: 36, // MAG_CAL_REPORT
    242: 104, // HOME_POSITION
    253: 83, // STATUSTEXT
  };

  /// Official MAVLink CRC-16/MCRF4XX implementation - must match the one
  /// in bluetooth_service.dart exactly, since this is used to VALIDATE
  /// incoming packets instead of generate outgoing ones.
  int _crc16(List<int> data, int msgId) {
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

  // ── Helpers ───────────────────────────────────────────────
  double _getFloat(List<int> p, int i) {
    final bytes = Uint8List.fromList(p.sublist(i, i + 4));
    return ByteData.sublistView(bytes).getFloat32(0, Endian.little);
  }

  int _getInt32(List<int> p, int i) {
    final val = p[i] | (p[i + 1] << 8) | (p[i + 2] << 16) | (p[i + 3] << 24);
    return val > 0x7FFFFFFF ? val - 0x100000000 : val;
  }

  int _getUint32(List<int> p, int i) =>
      (p[i] | (p[i + 1] << 8) | (p[i + 2] << 16) | (p[i + 3] << 24)) &
      0xFFFFFFFF;

  int _getUint16(List<int> p, int i) => p[i] | (p[i + 1] << 8);

  int _getInt16(List<int> p, int i) {
    final v = _getUint16(p, i);
    return v > 0x7FFF ? v - 0x10000 : v;
  }

  int _getInt8(List<int> p, int i) => p[i] > 0x7F ? p[i] - 0x100 : p[i];


  void feed(Uint8List data) {
    // Work with a read index and drop consumed bytes once per call
    // (removing them after every packet copied the whole buffer each time).
    _buffer.addAll(data);
    int pos = 0;
    while (_buffer.length - pos > 8) {
      // find either v1 (0xFE) or v2 (0xFD) start byte
      int start = -1;
      for (int i = pos; i < _buffer.length; i++) {
        if (_buffer[i] == 0xFE || _buffer[i] == 0xFD) {
          start = i;
          break;
        }
      }

      if (start == -1) {
        pos = _buffer.length;
        break;
      }
      pos = start;
      if (_buffer.length - pos < 6) break;

      final isMavV2 = _buffer[pos] == 0xFD;
      final len = _buffer[pos + 1];
      // Bit 0x01 of incompat_flags (byte index 2 in a v2 header) means this
      // packet is SIGNED, which appends an extra 13-byte signature block
      // after the CRC. Ignoring this made every signed packet look 13
      // bytes shorter than it really is, causing the parser to slice off
      // an incomplete packet and misread the leftover signature bytes as
      // the start of the next message - a very plausible source of the
      // intermittent garbage values we've been chasing.
      final incompatFlags = isMavV2 ? _buffer[pos + 2] : 0;
      final isSigned = isMavV2 && (incompatFlags & 0x01) != 0;
      if (isSigned) {
        print(
            "MAVLINK: SIGNED packet detected (msgId will show below) - using +13 byte signature offset");
      }

      // v1: header=6 + payload + crc(2) = len+8
      // v2: header=10 + payload + crc(2) [+ signature(13) if signed]
      final packetSize = isMavV2 ? len + 12 + (isSigned ? 13 : 0) : len + 8;

      if (_buffer.length - pos < packetSize) break;

      final packet = _buffer.sublist(pos, pos + packetSize);
      pos += packetSize;

      _parsePacket(packet, isMavV2: isMavV2, isSigned: isSigned);
    }
    if (pos > 0) _buffer.removeRange(0, pos);
  }

  void _parsePacket(List<int> raw,
      {bool isMavV2 = false, bool isSigned = false}) {
    List<int> p = raw;
    // v1: msgId at p[5], payload at p[6]
    // v2: msgId at p[7] (3 bytes), payload at p[10]
    final int msgId;
    final int payloadStart;

    if (isMavV2) {
      msgId = p[7] | (p[8] << 8) | (p[9] << 16); // 3-byte msg ID
      payloadStart = 10;
    } else {
      msgId = p[5];
      payloadStart = 6;
    }

    // ── CRC validation ──────────────────────────────────────
    // Reject anything that fails the checksum instead of trusting it
    // blindly. Without this, a single dropped/corrupted byte on the
    // Bluetooth link can cause a false resync mid-packet, which then gets
    // misread as a "valid" message with garbage field values (e.g. a
    // MISSION_ACK with a nonsense ack_type like 180, which isn't even a
    // real MAVLink result code - the giveaway that it was never a real
    // message at all).
    final int len =
        isMavV2 ? p.length - 12 - (isSigned ? 13 : 0) : p.length - 8;
    final int crcEnd = payloadStart + len;
    if (_crcExtra.containsKey(msgId) && crcEnd + 1 < p.length) {
      final int actualCrc = p[crcEnd] | (p[crcEnd + 1] << 8);
      final int expectedCrc = _crc16(p.sublist(1, crcEnd), msgId);
      if (actualCrc != expectedCrc) {
        print(
            "MAVLINK CRC MISMATCH msgId=$msgId - dropping corrupted/misaligned packet");
        return;
      }
    }

    // MAVLink2 trims trailing zero bytes from payloads. Re-pad with zeros so
    // fixed field offsets never read into the CRC/next packet (this was the
    // source of garbage values like heading 62219).
    p = [...raw.sublist(0, crcEnd), ...List<int>.filled(256, 0)];
    _curSys = isMavV2 ? raw[5] : raw[3];
    _curComp = isMavV2 ? raw[6] : raw[4];
    final ps = payloadStart; // shorter alias

    switch (msgId) {
      case 0: // HEARTBEAT
        final customMode = _getUint32(p, ps);
        final baseMode = p[ps + 6];
        final armed = (baseMode & 0x80) != 0;
        onMessage({
          'type': 'heartbeat',
          'ARM': armed ? 1.0 : 0.0,
          'MODE': VehicleModes.name(VehicleModes.kindOf(p[ps + 4]), customMode),
          'VTYPE': p[ps + 4], // MAV_TYPE
          'AUTOPILOT': p[ps + 5], // 3 = ArduPilot, 12 = PX4
        });
        break;

      case 1: // SYS_STATUS
        final voltageRaw = _getUint16(p, ps + 14);
        final currentRaw = _getInt16(p, ps + 16); // cA, -1 = unknown
        final remaining = _getInt8(p, ps + 30); // %, -1 = unknown
        onMessage({
          'type': 'sys_status',
          // MAV_SYS_STATUS_SENSOR bitmasks: present / enabled / healthy
          'SENS_PRESENT': _getUint32(p, ps),
          'SENS_ENABLED': _getUint32(p, ps + 4),
          'SENS_HEALTH': _getUint32(p, ps + 8),
          'BAT': voltageRaw / 1000.0,
          'CURRENT': currentRaw < 0 ? null : currentRaw / 100.0,
          'BAT_PCT': remaining < 0 ? null : remaining.toDouble(),
        });
        break;

      case 30: // ATTITUDE
        onMessage({
          'type': 'attitude',
          'ROLL': _getFloat(p, ps + 4) * 57.2958,
          'PITCH': _getFloat(p, ps + 8) * 57.2958,
          'YAW': _getFloat(p, ps + 12) * 57.2958,
        });
        break;

      case 24: // GPS_RAW_INT
        // Layout: time_usec(u64)@0, lat(i32)@8, lon(i32)@12, alt(i32)@16,
        //         eph(u16)@20, epv(u16)@22, vel(u16)@24, cog(u16)@26,
        //         fix_type(u8)@28, satellites_visible(u8)@29
        onMessage({
          'type': 'gps_raw',
          'lat_raw': _getInt32(p, ps + 8),
          'lon_raw': _getInt32(p, ps + 12),
          'ALT': _getInt32(p, ps + 16) / 1000.0,
          'SAT': p[ps + 29].toDouble(),
          'FIX': p[ps + 28].toDouble(), // 0-1 none, 2 2D, 3 3D, 4+ DGPS/RTK
          'HDOP': _getUint16(p, ps + 20) / 100.0,
        });
        break;

      case 33: // GLOBAL_POSITION_INT
        onMessage({
          'type': 'global_position',
          'lat_raw': _getInt32(p, ps + 4),
          'lon_raw': _getInt32(p, ps + 8),
          'ALT': _getInt32(p, ps + 12) / 1000.0, // above sea level
          'REL_ALT': _getInt32(p, ps + 16) / 1000.0, // above home
          'HEADING': _getUint16(p, ps + 26) / 100.0,
        });
        break;

      case 74: // VFR_HUD
        // Wire order (largest fields first): airspeed(f)@0, groundspeed(f)@4,
        // alt(f)@8, climb(f)@12, heading(i16)@16, throttle(u16)@18
        onMessage({
          'type': 'vfr_hud',
          'SPD': _getFloat(p, ps + 4), // groundspeed
          'ALT': _getFloat(p, ps + 8),
          'CLIMB': _getFloat(p, ps + 12),
          'HEADING': _getInt16(p, ps + 16).toDouble(),
          'THROTTLE': _getUint16(p, ps + 18).toDouble(),
        });
        break;

      case 242: // HOME_POSITION: lat(i32)@0, lon(i32)@4, alt(i32)@8
        onMessage({
          'type': 'home',
          'lat': _getInt32(p, ps) / 1e7,
          'lon': _getInt32(p, ps + 4) / 1e7,
        });
        break;

      case 253: // STATUSTEXT: severity(u8)@0, text(char[50])@1
        final chars = p.sublist(ps + 1, ps + 51).takeWhile((c) => c != 0);
        onMessage({
          'type': 'statustext',
          'severity': p[ps].toDouble(), // 0-3 error, 4 warning, 5-7 info
          'text': String.fromCharCodes(chars),
        });
        break;

      // ── Mission protocol: UPLOAD side ──────────────────────
      // These arrive when WE are sending waypoints and the drone is
      // asking for them one at a time.

      case 40: // MISSION_REQUEST (older ArduPilot versions)
      case 51: // MISSION_REQUEST_INT (modern ArduPilot - preferred)
        final reqSeq = _getUint16(p, ps);
        print("MAVLINK >>> MISSION_REQUEST seq=$reqSeq (msgId=$msgId)");
        onMessage({
          'type': 'mission_request',
          'seq': reqSeq.toDouble(),
        });
        break;

      case 47: // MISSION_ACK - final response to an upload, or our own ack echoed
        final ackType = p[ps + 2];
        final hexDump =
            p.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
        print("MAVLINK >>> MISSION_ACK type=$ackType  RAW BYTES: [$hexDump]");
        onMessage({
          'type': 'mission_ack',
          'ack_type': ackType.toDouble(), // 0 = MAV_MISSION_ACCEPTED
        });
        break;

      // ── Mission protocol: DOWNLOAD side ────────────────────
      // These arrive when WE requested the mission list and the drone is
      // sending back how many items it has, then each item's data.

      case 44: // MISSION_COUNT (drone telling us how many waypoints it has)
        onMessage({
          'type': 'mission_count',
          'count': _getUint16(p, ps).toDouble(),
        });
        break;

      case 73: // MISSION_ITEM_INT (drone sending us one waypoint's data)
        onMessage({
          'type': 'mission_item',
          'seq': _getUint16(p, ps + 28).toDouble(),
          'lat': _getInt32(p, ps + 16) / 1e7,
          'lon': _getInt32(p, ps + 20) / 1e7,
          'alt': _getFloat(p, ps + 24),
          'cmd': _getUint16(p, ps + 30).toDouble(), // MAV_CMD (16 WP, 22 TAKEOFF...)
          'frame': p[ps + 34].toDouble(),
        });
        break;

      case 65: // RC_CHANNELS: time u32@0, chan1..18 u16 @4.., chancount u8@40, rssi u8@41
        onMessage({
          'type': 'rc_channels',
          'chans': [for (int i = 0; i < 18; i++) _getUint16(p, ps + 4 + i * 2)],
          'count': p[ps + 40],
          'rssi': p[ps + 41], // 0-254, 255 = unknown
        });
        break;

      case 22: // PARAM_VALUE: value f32@0, count u16@4, index u16@6, id char[16]@8, type u8@24
        final idChars = p.sublist(ps + 8, ps + 24).takeWhile((c) => c != 0);
        onMessage({
          'type': 'param_value',
          'PARAM_ID': String.fromCharCodes(idChars),
          'PARAM_VALUE': _getFloat(p, ps),
          'PARAM_COUNT': _getUint16(p, ps + 4).toDouble(),
          'PARAM_INDEX': _getUint16(p, ps + 6).toDouble(),
        });
        break;

      case 77: // COMMAND_ACK: command u16@0, result u8@2, progress u8@3
        onMessage({
          'type': 'command_ack',
          'command': _getUint16(p, ps),
          'result': p[ps + 2], // 0 accepted, 1 temp rejected, 2 denied, 3 unsupported, 4 failed, 5 in progress
          'progress': p[ps + 3],
        });
        break;

      case 76: // COMMAND_LONG from the FC (accel cal asks for the next position)
        onMessage({
          'type': 'command_long',
          'command': _getUint16(p, ps + 28),
          'p1': _getFloat(p, ps),
        });
        break;

      case 109: // RADIO_STATUS: rxerrors u16@0, fixed u16@2, rssi@4, remrssi@5, txbuf@6
        onMessage({
          'type': 'radio_status',
          'rssi': p[ps + 4],
          'remrssi': p[ps + 5],
          'txbuf': p[ps + 6],
          'rxerrors': _getUint16(p, ps),
        });
        break;

      case 148: // AUTOPILOT_VERSION: caps u64@0, uid u64@8, flight_sw u32@16, middleware@20, os@24, board_version u32@28, vendor u16@32, product u16@34
        onMessage({
          'type': 'autopilot_version',
          'fw': _getUint32(p, ps + 16),
          'board': _getUint32(p, ps + 28),
          'vendor': _getUint16(p, ps + 32),
          'product': _getUint16(p, ps + 34),
        });
        break;

      case 241: // VIBRATION: time u64@0, vibe xyz f32 @8/12/16, clipping 0..2 u32 @20/24/28
        onMessage({
          'type': 'vibration',
          'x': _getFloat(p, ps + 8),
          'y': _getFloat(p, ps + 12),
          'z': _getFloat(p, ps + 16),
          'clip': [_getUint32(p, ps + 20), _getUint32(p, ps + 24), _getUint32(p, ps + 28)],
        });
        break;

      case 193: // EKF_STATUS_REPORT: vel, pos_h, pos_v, compass, terrain variances f32, flags u16@20
        onMessage({
          'type': 'ekf_status',
          'vel': _getFloat(p, ps),
          'posH': _getFloat(p, ps + 4),
          'posV': _getFloat(p, ps + 8),
          'compass': _getFloat(p, ps + 12),
          'terrain': _getFloat(p, ps + 16),
          'flags': _getUint16(p, ps + 20),
        });
        break;

      case 191: // MAG_CAL_PROGRESS: compass_id@12, cal_status@14, attempt@15, completion_pct@16
        onMessage({
          'type': 'mag_cal_progress',
          'compass': p[ps + 12],
          'status': p[ps + 14],
          'attempt': p[ps + 15],
          'pct': p[ps + 16],
          // completion_mask[10] @17: one bit per section of ArduPilot's 80-section geodesic grid
          'mask': p.sublist(ps + 17, ps + 27),
        });
        break;

      case 192: // MAG_CAL_REPORT: fitness f32@0, ofs xyz @4.., compass_id@40, cal_status@42, autosaved@43
        onMessage({
          'type': 'mag_cal_report',
          'fitness': _getFloat(p, ps),
          'ofs': [_getFloat(p, ps + 4), _getFloat(p, ps + 8), _getFloat(p, ps + 12)],
          'diag': [_getFloat(p, ps + 16), _getFloat(p, ps + 20), _getFloat(p, ps + 24)],
          'compass': p[ps + 40],
          'status': p[ps + 42], // 4 = success
          'autosaved': p[ps + 43],
        });
        break;

      default:
        break;
    }
  }
}
