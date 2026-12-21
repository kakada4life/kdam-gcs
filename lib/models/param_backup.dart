import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

/// One saved parameter file.
class ParamBackupFile {
  final File file;
  final String name;
  final DateTime time;
  final int count;
  ParamBackupFile(this.file, this.name, this.time, this.count);
  bool get isAuto => name.startsWith('auto_');
}

/// A parameter that differs between the FC and a backup.
class ParamChange {
  final String id;
  final double? current; // null = not on this FC (yet)
  final double backup;
  ParamChange(this.id, this.current, this.backup);
}

/// Parameter backups as Mission Planner-style `.param` files
/// (`NAME,VALUE` per line), so they also open in Mission Planner / QGC / MAVProxy.
class ParamBackups {
  static const maxAuto = 20;

  /// Linux: ~/Documents/KDAM_GCS/param_backups
  /// Windows: %USERPROFILE%\Documents\KDAM_GCS\param_backups
  /// Android: the app's folder on the shared storage (Android/data/<app>/files/param_backups)
  static Future<Directory> dir() async {
    Directory base;
    if (Platform.isLinux || Platform.isWindows) {
      final home = Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'] ?? '.';
      final sep = Platform.pathSeparator;
      base = Directory('$home${sep}Documents${sep}KDAM_GCS');
      // backups made before the rename (Drone GCS -> KDAM GCS)
      final old = Directory('$home${sep}Documents${sep}DroneGCS');
      if (!base.existsSync() && old.existsSync()) {
        try {
          old.renameSync(base.path);
        } catch (_) {}
      }
    } else {
      base = (await getExternalStorageDirectory()) ?? await getApplicationDocumentsDirectory();
    }
    final d = Directory('${base.path}${Platform.pathSeparator}param_backups');
    await d.create(recursive: true);
    return d;
  }

  static Future<List<ParamBackupFile>> list() async {
    final d = await dir();
    final out = <ParamBackupFile>[];
    for (final e in d.listSync().whereType<File>()) {
      if (!e.path.endsWith('.param')) continue;
      final name = e.uri.pathSegments.last.replaceAll('.param', '');
      int count = 0;
      try {
        count = (await read(e)).length;
      } catch (_) {}
      out.add(ParamBackupFile(e, name, e.lastModifiedSync(), count));
    }
    out.sort((a, b) => b.time.compareTo(a.time));
    return out;
  }

  /// Shortest decimal text that gives back the same float32 the FC stores.
  static String fmt(double v) {
    if (v == v.roundToDouble() && v.abs() < 1e9) return v.toInt().toString();
    final f = Float32List(1)..[0] = v;
    final target = f[0];
    for (int p = 1; p <= 9; p++) {
      final s = v.toStringAsPrecision(p);
      f[0] = double.parse(s);
      if (f[0] == target) return _trim(s);
    }
    return v.toString();
  }

  static String _trim(String s) {
    if (!s.contains('.') || s.contains('e')) return s;
    s = s.replaceFirst(RegExp(r'0+$'), '');
    return s.endsWith('.') ? s.substring(0, s.length - 1) : s;
  }

  static String safeName(String n) => n.trim().replaceAll(RegExp(r'[^A-Za-z0-9_\-. ]'), '_').replaceAll(' ', '_');

  static String stamp(DateTime t) =>
      '${t.year}-${_2(t.month)}-${_2(t.day)}_${_2(t.hour)}${_2(t.minute)}';
  static String _2(int v) => v.toString().padLeft(2, '0');

  static Future<File> save(Map<String, double> values, String name, {String? note}) async {
    final d = await dir();
    var file = File('${d.path}/${safeName(name)}.param');
    for (int i = 2; await file.exists(); i++) {
      file = File('${d.path}/${safeName(name)}_$i.param');
    }
    final ids = values.keys.toList()..sort();
    final b = StringBuffer()
      ..writeln('# KDAM GCS parameter backup')
      ..writeln('# saved ${DateTime.now().toIso8601String()} · ${ids.length} parameters')
      ..writeln(note != null ? '# $note' : '#');
    for (final id in ids) {
      b.writeln('$id,${fmt(values[id]!)}');
    }
    await file.writeAsString(b.toString());
    return file;
  }

  /// Reads `NAME,VALUE`, `NAME VALUE` / tab, and QGC's `sys comp NAME VALUE type` lines.
  static Future<Map<String, double>> read(File f) async {
    final out = <String, double>{};
    for (var line in await f.readAsLines()) {
      line = line.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final parts = line.split(RegExp(r'[,\s]+'));
      String? id;
      double? v;
      if (parts.length >= 4 && int.tryParse(parts[0]) != null && int.tryParse(parts[1]) != null) {
        id = parts[2];
        v = double.tryParse(parts[3]);
      } else if (parts.length >= 2) {
        id = parts[0];
        v = double.tryParse(parts[1]);
      }
      if (id != null && v != null && RegExp(r'^[A-Z0-9_]{1,16}$').hasMatch(id)) out[id] = v;
    }
    return out;
  }

  /// Values that belong to this physical board / boot and must never be
  /// copied back: sensor IDs, statistics, ground pressure, firmware info.
  static bool skip(String id) =>
      id.startsWith('STAT_') ||
      id == 'FORMAT_VERSION' ||
      id.startsWith('SYSID_SW') ||
      id.contains('_DEV_ID') ||
      id.endsWith('_DEVID') ||
      RegExp(r'^INS_(ACC|GYR)\d?_ID$').hasMatch(id) ||
      RegExp(r'^COMPASS_PRIO\d_ID$').hasMatch(id) ||
      RegExp(r'^BARO\d?_GND_PRESS$').hasMatch(id) ||
      id.startsWith('GND_ABS_PRESS') ||
      id == 'MIS_TOTAL' ||
      id == 'FENCE_TOTAL' ||
      id == 'RALLY_TOTAL';

  static bool _same(double a, double b) {
    final f = Float32List(2)
      ..[0] = a
      ..[1] = b;
    return f[0] == f[1] || (f[0] - f[1]).abs() <= 1e-6 * (f[0].abs() > 1 ? f[0].abs() : 1);
  }

  /// What would change on the FC if this backup were restored.
  static List<ParamChange> diff(Map<String, double> backup, Map<String, double> current) {
    final out = <ParamChange>[];
    final ids = backup.keys.toList()..sort();
    for (final id in ids) {
      if (skip(id)) continue;
      final cur = current[id];
      if (cur == null || !_same(cur, backup[id]!)) out.add(ParamChange(id, cur, backup[id]!));
    }
    return out;
  }

  /// Saves an automatic backup unless one was made in the last 12 hours,
  /// and keeps only the newest [maxAuto] automatic ones.
  static Future<File?> autoBackup(Map<String, double> values) async {
    final all = await list();
    final autos = all.where((b) => b.isAuto).toList();
    if (autos.isNotEmpty && DateTime.now().difference(autos.first.time).inHours < 12) return null;
    final f = await save(values, 'auto_${stamp(DateTime.now())}', note: 'automatic backup on connect');
    final again = (await list()).where((b) => b.isAuto).toList();
    for (final old in again.skip(maxAuto)) {
      try {
        await old.file.delete();
      } catch (_) {}
    }
    return f;
  }
}
