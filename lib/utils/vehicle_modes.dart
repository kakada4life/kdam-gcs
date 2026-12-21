/// ArduPilot vehicle families and their flight-mode numbers (custom_mode).
enum VehicleKind { copter, plane, rover, sub, unknown }

class VehicleModes {
  /// MAV_TYPE from HEARTBEAT -> ArduPilot firmware family.
  static VehicleKind kindOf(int mavType) {
    switch (mavType) {
      case 2: // quad
      case 3: // coaxial
      case 4: // heli
      case 13: // hexa
      case 14: // octo
      case 15: // tri
      case 29: // dodecarotor
      case 35: // decarotor
        return VehicleKind.copter;
      case 1: // fixed wing
      case 16: // flapping wing
      case 19: // VTOL types (QuadPlane)
      case 20:
      case 21:
      case 22:
      case 23:
      case 24:
      case 25:
        return VehicleKind.plane;
      case 10: // ground rover
      case 11: // surface boat
        return VehicleKind.rover;
      case 12: // submarine
        return VehicleKind.sub;
    }
    return VehicleKind.unknown;
  }

  /// MAV_TYPE values that are never "the vehicle" (GCS, gimbals, radios, ...).
  static bool isVehicleType(int mavType) =>
      !const {6, 18, 26, 27, 30, 31, 32, 33, 34, 36, 37, 38, 39, 40, 41, 42}.contains(mavType);

  static const copter = {
    0: 'STABILIZE', 1: 'ACRO', 2: 'ALT_HOLD', 3: 'AUTO', 4: 'GUIDED', 5: 'LOITER', 6: 'RTL',
    7: 'CIRCLE', 9: 'LAND', 11: 'DRIFT', 13: 'SPORT', 14: 'FLIP', 15: 'AUTOTUNE', 16: 'POSHOLD',
    17: 'BRAKE', 18: 'THROW', 19: 'AVOID_ADSB', 20: 'GUIDED_NOGPS', 21: 'SMART_RTL',
    22: 'FLOWHOLD', 23: 'FOLLOW', 24: 'ZIGZAG', 25: 'SYSTEMID', 26: 'AUTOROTATE', 27: 'AUTO_RTL',
    28: 'TURTLE',
  };

  static const plane = {
    0: 'MANUAL', 1: 'CIRCLE', 2: 'STABILIZE', 3: 'TRAINING', 4: 'ACRO', 5: 'FBWA', 6: 'FBWB',
    7: 'CRUISE', 8: 'AUTOTUNE', 10: 'AUTO', 11: 'RTL', 12: 'LOITER', 13: 'TAKEOFF',
    14: 'AVOID_ADSB', 15: 'GUIDED', 17: 'QSTABILIZE', 18: 'QHOVER', 19: 'QLOITER', 20: 'QLAND',
    21: 'QRTL', 22: 'QAUTOTUNE', 23: 'QACRO', 24: 'THERMAL', 25: 'LOITER_ALT_QLAND', 26: 'AUTOLAND',
  };

  static const rover = {
    0: 'MANUAL', 1: 'ACRO', 3: 'STEERING', 4: 'HOLD', 5: 'LOITER', 6: 'FOLLOW', 7: 'SIMPLE',
    8: 'DOCK', 9: 'CIRCLE', 10: 'AUTO', 11: 'RTL', 12: 'SMART_RTL', 15: 'GUIDED',
  };

  static const sub = {
    0: 'STABILIZE', 1: 'ACRO', 2: 'ALT_HOLD', 3: 'AUTO', 4: 'GUIDED', 7: 'CIRCLE', 9: 'SURFACE',
    16: 'POSHOLD', 19: 'MANUAL', 20: 'MOTOR_DETECT', 21: 'SURFTRAK',
  };

  static Map<int, String> table(VehicleKind k) {
    switch (k) {
      case VehicleKind.plane:
        return plane;
      case VehicleKind.rover:
        return rover;
      case VehicleKind.sub:
        return sub;
      default:
        return copter;
    }
  }

  static String name(VehicleKind k, int mode) => table(k)[mode] ?? 'MODE_$mode';

  static int? number(VehicleKind k, String name) {
    for (final e in table(k).entries) {
      if (e.value == name) return e.key;
    }
    return null;
  }

  /// The modes offered in the flight screen's quick picker.
  static List<String> quickModes(VehicleKind k) {
    switch (k) {
      case VehicleKind.plane:
        return ['MANUAL', 'STABILIZE', 'FBWA', 'FBWB', 'CRUISE', 'LOITER', 'AUTO', 'RTL', 'QHOVER', 'QLOITER', 'QLAND', 'QRTL'];
      case VehicleKind.rover:
        return ['MANUAL', 'HOLD', 'ACRO', 'STEERING', 'LOITER', 'AUTO', 'RTL', 'SMART_RTL', 'GUIDED'];
      case VehicleKind.sub:
        return ['MANUAL', 'STABILIZE', 'ALT_HOLD', 'POSHOLD', 'SURFACE', 'AUTO', 'GUIDED'];
      default:
        return ['STABILIZE', 'ALT_HOLD', 'LOITER', 'POSHOLD', 'GUIDED', 'AUTO', 'RTL', 'LAND'];
    }
  }

  static String label(VehicleKind k) => const {
        VehicleKind.copter: 'ArduCopter',
        VehicleKind.plane: 'ArduPlane',
        VehicleKind.rover: 'ArduRover',
        VehicleKind.sub: 'ArduSub',
        VehicleKind.unknown: 'Unknown vehicle',
      }[k]!;
}
