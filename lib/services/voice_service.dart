import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:path_provider/path_provider.dart';

import '../models/drone_state.dart';
import '../models/param_store.dart';

/// Spoken callouts so the pilot can keep their eyes on the drone:
/// connection, arm/disarm, mode changes, battery, high vibration and
/// important FC messages (failsafes, arming refusals).
///
/// Linux: speech-dispatcher (`spd-say`). Android: the system TTS engine.
class VoiceService extends ChangeNotifier {
  final DroneState state;
  final ParamStore params;

  bool enabled = true;
  FlutterTts? _tts;
  bool _spdSay = false;
  Timer? _timer;

  // previous values, to detect changes
  bool _wasConnected = false;
  bool _wasAlive = false;
  DateTime? _deadSince;
  bool _lostSpoken = false;
  bool? _wasArmed;
  String? _lastMode;
  FcMessage? _lastMsg;
  double? _vFilt;
  double _vMax = 0;
  double? _lastVoltSpoken;
  DateTime _lastLowWarn = DateTime(2000);
  DateTime? _vibeBadSince;
  DateTime _lastVibeWarn = DateTime(2000);
  final Map<String, DateTime> _recentText = {};

  VoiceService(this.state, this.params) {
    _init();
  }

  Future<void> _init() async {
    if (Platform.isLinux) {
      _spdSay = File('/usr/bin/spd-say').existsSync();
    } else {
      try {
        _tts = FlutterTts();
        await _tts!.setSpeechRate(0.5);
        await _tts!.awaitSpeakCompletion(false);
      } catch (_) {
        _tts = null;
      }
    }
    await _loadSettings();
    state.addListener(_onState);
    // link-loss and battery need a clock: no packets = no state updates
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
  }

  // ── settings (a small JSON file next to the app data) ────
  Future<File> _settingsFile() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/settings.json');
  }

  Future<void> _loadSettings() async {
    try {
      final f = await _settingsFile();
      if (await f.exists()) {
        final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        enabled = j['voice'] as bool? ?? true;
      }
    } catch (_) {}
    notifyListeners();
  }

  Future<void> setEnabled(bool on) async {
    enabled = on;
    notifyListeners();
    if (on) say('Voice callouts on', force: true);
    try {
      final f = await _settingsFile();
      await f.parent.create(recursive: true);
      Map<String, dynamic> j = {};
      if (await f.exists()) j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      j['voice'] = on;
      await f.writeAsString(jsonEncode(j));
    } catch (_) {}
  }

  bool get available => _spdSay || _tts != null;

  // ── speaking ─────────────────────────────────────────────
  /// [urgent] interrupts whatever is being said.
  void say(String text, {bool urgent = false, bool force = false}) {
    if (!enabled && !force) return;
    if (_spdSay) {
      Process.run('spd-say', [
        '-r', '10', // a little faster than default
        if (urgent) ...['-P', 'important'],
        text,
      ]).catchError((_) => ProcessResult(0, 1, '', ''));
    } else if (_tts != null) {
      if (urgent) _tts!.stop();
      _tts!.speak(text);
    }
  }

  // ── event detection ──────────────────────────────────────
  void _onState() {
    final s = state;

    if (s.connected && !_wasConnected) say('Connected');
    _wasConnected = s.connected;
    if (!s.connected) {
      _wasArmed = null;
      _lastMode = null;
      return;
    }

    if (_wasArmed != null && s.armed != _wasArmed) {
      say(s.armed ? 'Armed' : 'Disarmed', urgent: true);
      if (s.armed) _lastVoltSpoken = null;
    }
    _wasArmed = s.armed;

    if (s.mode != '---' && s.mode != _lastMode) {
      if (_lastMode != null) say(_modeName(s.mode));
      _lastMode = s.mode;
    }

    // new FC messages (list is newest first)
    if (s.messages.isNotEmpty && !identical(s.messages.first, _lastMsg)) {
      final fresh = <FcMessage>[];
      for (final m in s.messages) {
        if (identical(m, _lastMsg)) break;
        fresh.add(m);
        if (fresh.length > 5) break;
      }
      final first = _lastMsg == null; // don't read the backlog on connect
      _lastMsg = s.messages.first;
      if (!first) {
        for (final m in fresh.reversed) {
          _maybeSpeakMessage(m);
        }
      }
    }
  }

  void _maybeSpeakMessage(FcMessage m) {
    final t = m.text.trim();
    final lower = t.toLowerCase();
    // PreArm messages repeat every 30 s on the ground: too chatty to speak
    if (lower.startsWith('prearm')) return;
    final important = m.severity <= 2 ||
        lower.contains('failsafe') ||
        lower.startsWith('arm:') ||
        lower.contains('crash') ||
        lower.contains('ekf variance') ||
        lower.contains('lost');
    if (!important) return;
    final now = DateTime.now();
    final last = _recentText[t];
    if (last != null && now.difference(last).inSeconds < 15) return;
    _recentText[t] = now;
    var spoken = t.replaceFirst(RegExp(r'^Arm: ', caseSensitive: false), 'Arming refused: ');
    if (spoken.length > 90) spoken = spoken.substring(0, 90);
    say(spoken, urgent: m.severity <= 2);
  }

  void _tick() {
    final s = state;
    if (!enabled || !s.connected) {
      _wasAlive = false;
      _deadSince = null;
      _lostSpoken = false;
      return;
    }
    final now = DateTime.now();

    // telemetry lost / restored (2 s without packets, spoken after 3 s more)
    final alive = s.linkAlive;
    if (!alive) {
      _deadSince ??= now;
      if (_wasAlive && !_lostSpoken && now.difference(_deadSince!).inSeconds >= 3) {
        say('Telemetry lost', urgent: true);
        _lostSpoken = true;
      }
    } else {
      if (_lostSpoken) say('Telemetry restored');
      _deadSince = null;
      _lostSpoken = false;
      _wasAlive = true;
    }

    _battery(now);
    _vibration(now);
  }

  void _battery(DateTime now) {
    final v = state.voltage;
    if (v < 5) {
      _vFilt = null; // no battery (USB only)
      return;
    }
    // smooth out throttle sag: ~5 s time constant
    _vFilt = _vFilt == null ? v : _vFilt! + (v - _vFilt!) * 0.2;
    final vf = _vFilt!;
    if (v > _vMax) _vMax = v;
    final cells = (_vMax / 4.25).ceil().clamp(1, 12);
    final low = (params.values['BATT_LOW_VOLT'] ?? 0) > 0 ? params.values['BATT_LOW_VOLT']! : cells * 3.5;
    final crit = (params.values['BATT_CRT_VOLT'] ?? 0) > 0 ? params.values['BATT_CRT_VOLT']! : cells * 3.3;
    final txt = vf.toStringAsFixed(1);

    if (vf < crit) {
      if (now.difference(_lastLowWarn).inSeconds >= 15) {
        say('Battery critical, $txt volts. Land now.', urgent: true);
        _lastLowWarn = now;
      }
      return;
    }
    if (vf < low) {
      if (now.difference(_lastLowWarn).inSeconds >= (state.armed ? 30 : 120)) {
        say('Battery low, $txt volts', urgent: true);
        _lastLowWarn = now;
      }
      return;
    }
    // in flight: a voltage callout every 0.5 V
    if (state.armed) {
      _lastVoltSpoken ??= vf;
      if (_lastVoltSpoken! - vf >= 0.5) {
        say('Battery $txt volts');
        _lastVoltSpoken = vf;
      }
    }
  }

  void _vibration(DateTime now) {
    if (!state.armed || !state.hasVibe || state.vibeLevel < 2) {
      _vibeBadSince = null;
      return;
    }
    _vibeBadSince ??= now;
    if (now.difference(_vibeBadSince!).inSeconds >= 3 && now.difference(_lastVibeWarn).inSeconds >= 30) {
      say(state.clippingRecently ? 'High vibration, accelerometer clipping' : 'High vibration');
      _lastVibeWarn = now;
    }
  }

  static String _modeName(String m) {
    const names = {
      'STABILIZE': 'Stabilize',
      'ACRO': 'Acro',
      'ALT_HOLD': 'Altitude hold',
      'AUTO': 'Auto mission',
      'GUIDED': 'Guided',
      'LOITER': 'Loiter',
      'RTL': 'Return to launch',
      'CIRCLE': 'Circle',
      'LAND': 'Land',
      'SPORT': 'Sport',
      'POSHOLD': 'Position hold',
      'BRAKE': 'Brake',
    };
    return names[m] ?? m.replaceAll('_', ' ').toLowerCase();
  }

  @override
  void dispose() {
    _timer?.cancel();
    state.removeListener(_onState);
    _tts?.stop();
    super.dispose();
  }
}
