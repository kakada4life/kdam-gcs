import 'dart:async';
import 'package:flutter/foundation.dart';
import '../services/bluetooth_service.dart';

/// All flight-controller parameters, kept in sync with the FC.
///  - loadAll(): PARAM_REQUEST_LIST, then re-requests any missing indexes
///    (lossy links like LoRa drop a few).
///  - set(): PARAM_SET and waits for the FC's PARAM_VALUE echo (retries 3x).
class ParamStore extends ChangeNotifier {
  final BluetoothService link;
  late final StreamSubscription _sub;

  final Map<String, double> values = {};
  final Map<int, String> _byIndex = {};
  int total = 0;
  bool loading = false;
  DateTime _lastRx = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _loadStart = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _gapTimer;
  final Map<String, List<Completer<double>>> _waiters = {};
  bool _notifyQueued = false;

  /// Parameters changed this session that only take effect after a reboot.
  final Set<String> needsReboot = {};
  static const _rebootPrefixes = [
    'FRAME_', 'SERIAL', 'BARO_PROBE', 'BATT_MONITOR', 'GPS_TYPE', 'GPS1_TYPE',
    'GPS2_TYPE', 'INS_', 'COMPASS_TYPE', 'BRD_', 'CAN_', 'RC_PROTOCOLS',
  ];

  ParamStore(this.link) {
    _sub = link.telemetryStream.listen(_onMessage);
  }

  bool get complete => total > 0 && _byIndex.length >= total;
  double get progress => total == 0 ? 0 : (_byIndex.length / total).clamp(0, 1);
  int get received => _byIndex.length;
  double? operator [](String id) => values[id];
  bool has(String id) => values.containsKey(id);

  void _notifySoon() {
    if (_notifyQueued) return;
    _notifyQueued = true;
    Timer(const Duration(milliseconds: 100), () {
      _notifyQueued = false;
      notifyListeners();
    });
  }

  void _onMessage(Map<String, dynamic> d) {
    if (d['type'] == 'disconnected') {
      _stopLoading();
      return;
    }
    if (d['type'] != 'param_value') return;
    final id = d['PARAM_ID'] as String;
    final v = d['PARAM_VALUE'] as double;
    final count = (d['PARAM_COUNT'] as double).toInt();
    final idx = (d['PARAM_INDEX'] as double).toInt();
    values[id] = v;
    if (idx != 0xFFFF && idx < count) _byIndex[idx] = id;
    if (count > 0) total = count;
    _lastRx = DateTime.now();
    final ws = _waiters.remove(id);
    if (ws != null) {
      for (final w in ws) {
        if (!w.isCompleted) w.complete(v);
      }
    }
    if (loading && complete) _stopLoading();
    _notifySoon();
  }

  void _stopLoading() {
    _gapTimer?.cancel();
    _gapTimer = null;
    if (loading) {
      loading = false;
      _notifySoon();
    }
  }

  /// Download every parameter. Safe to call again to refresh.
  void loadAll() {
    if (!link.isConnected) return;
    _gapTimer?.cancel();
    values.clear();
    _byIndex.clear();
    total = 0;
    loading = true;
    _loadStart = DateTime.now();
    _lastRx = DateTime.now();
    notifyListeners();
    link.sendParamRequestList();
    _gapTimer = Timer.periodic(const Duration(milliseconds: 800), (_) {
      final now = DateTime.now();
      final quiet = now.difference(_lastRx).inMilliseconds;
      if (total == 0) {
        // nothing yet: the list request may have been lost
        if (quiet > 4000) {
          link.sendParamRequestList();
          _lastRx = now;
        }
        if (now.difference(_loadStart).inSeconds > 30) _stopLoading();
        return;
      }
      if (complete) {
        _stopLoading();
        return;
      }
      // stream has gone quiet: ask for the missing ones by index, a few at a time
      if (quiet > 1500) {
        int asked = 0;
        for (int i = 0; i < total && asked < 15; i++) {
          if (!_byIndex.containsKey(i)) {
            link.sendParamRequestRead('', index: i);
            asked++;
          }
        }
        if (quiet > 20000) _stopLoading(); // give up; partial list stays usable
      }
    });
  }

  Future<double?> _waitFor(String id, Duration timeout) {
    final c = Completer<double>();
    _waiters.putIfAbsent(id, () => []).add(c);
    return c.future.timeout(timeout, onTimeout: () {
      _waiters[id]?.remove(c);
      return double.nan;
    }).then((v) => v.isNaN ? null : v);
  }

  /// Read one parameter from the FC.
  Future<double?> fetch(String id) async {
    for (int attempt = 0; attempt < 3; attempt++) {
      link.sendParamRequestRead(id);
      final v = await _waitFor(id, const Duration(seconds: 2));
      if (v != null) return v;
    }
    return null;
  }

  /// Write a parameter and wait until the FC confirms it. Returns the value
  /// the FC actually stored (it may clamp/round), or null on no answer.
  Future<double?> set(String id, double value) async {
    if (!link.isConnected) return null;
    for (int attempt = 0; attempt < 3; attempt++) {
      link.sendParamSet(id, value);
      final v = await _waitFor(id, const Duration(seconds: 2));
      if (v != null) {
        if (_rebootPrefixes.any((p) => id.startsWith(p))) needsReboot.add(id);
        _notifySoon();
        return v;
      }
    }
    return null;
  }

  /// Ask for a reboot without a specific parameter (e.g. after a restore).
  void markReboot(String why) {
    needsReboot.add(why);
    notifyListeners();
  }

  void clearRebootFlag() {
    needsReboot.clear();
    notifyListeners();
  }

  @override
  void dispose() {
    _gapTimer?.cancel();
    _sub.cancel();
    super.dispose();
  }
}
