import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../models/drone_state.dart';
import '../models/param_store.dart';
import '../models/param_backup.dart';
import '../services/bluetooth_service.dart';
import '../widgets/flight/gcs_ui.dart';
import '../widgets/setup/setup_widgets.dart';
import '../widgets/setup/mag_coverage.dart';

/// Vehicle setup: frame, calibration, sensors, ports, flight modes,
/// failsafes, motor test and the full parameter list.
class SetupScreen extends StatefulWidget {
  final BluetoothService link;
  final ParamStore params;
  final DroneState state;
  const SetupScreen({super.key, required this.link, required this.params, required this.state});

  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _Section {
  final String title;
  final IconData icon;
  const _Section(this.title, this.icon);
}

const _sections = [
  _Section('Overview', Icons.dashboard_outlined),
  _Section('Frame', Icons.toys_outlined),
  _Section('Calibration', Icons.explore_outlined),
  _Section('Radio', Icons.settings_remote),
  _Section('Sensors', Icons.sensors),
  _Section('Ports', Icons.cable),
  _Section('Flight modes', Icons.tune),
  _Section('Failsafe', Icons.shield_outlined),
  _Section('Motor test', Icons.rotate_right),
  _Section('Backup', Icons.save_outlined),
  _Section('Parameters', Icons.list_alt),
];

const _copterModes = {
  0: 'Stabilize', 1: 'Acro', 2: 'AltHold', 3: 'Auto', 4: 'Guided', 5: 'Loiter',
  6: 'RTL', 7: 'Circle', 9: 'Land', 11: 'Drift', 13: 'Sport', 15: 'AutoTune',
  16: 'PosHold', 17: 'Brake', 18: 'Throw', 21: 'SmartRTL',
};

const _ackText = {
  0: 'accepted', 1: 'temporarily rejected', 2: 'denied', 3: 'not supported',
  4: 'failed', 5: 'in progress', 6: 'cancelled',
};

class _SetupScreenState extends State<SetupScreen> {
  int _sel = 0;
  StreamSubscription? _sub;

  // calibration state
  int? _accelPos; // position the FC asks for (1..6), null = idle
  String _accelMsg = '';
  int? _magPct;
  String _magMsg = '';
  bool _magRetry = true; // like Mission Planner: the FC restarts by itself after a failed attempt
  int _magAttempt = 0;
  List<int>? _magMask; // MAG_CAL_PROGRESS completion_mask (80 sections)
  Map<String, dynamic>? _magFail; // last failed MAG_CAL_REPORT
  int _magFailCov = 0; // coverage when that attempt failed
  Map<String, dynamic>? _magDone; // successful MAG_CAL_REPORT
  String _calMsg = '';
  final Map<int, int> _lastAck = {}; // command -> result

  // motor test
  bool _propsOff = false;
  double _motorPct = 8;
  double _motorSecs = 2;

  // parameters page
  String _filter = '';

  // backups
  List<ParamBackupFile>? _backups;
  String _backupDir = '';
  final TextEditingController _bkName = TextEditingController();
  bool _bkBusy = false;

  // radio calibration
  bool _rcCal = false;
  bool _rcSaving = false;
  final List<int> _rcMin = List.filled(16, 9999);
  final List<int> _rcMax = List.filled(16, 0);

  ParamStore get params => widget.params;
  DroneState get st => widget.state;
  BluetoothService get link => widget.link;

  @override
  void initState() {
    super.initState();
    _sub = link.telemetryStream.listen(_onMsg);
    // (stray PARAM_VALUEs can arrive before a load, so check completeness, not total)
    if (!params.complete && !params.loading && link.isConnected) params.loadAll();
    // live stick positions for the Radio / Flight modes pages (slower over a radio link)
    link.setMessageRate(65, st.hasRadio ? 4 : 10);
  }

  @override
  void dispose() {
    _bkName.dispose();
    _sub?.cancel();
    if (link.isConnected) link.setMessageRate(65, 0); // back to the FC's normal rate
    if (_magPct != null) _magStreams(false);
    super.dispose();
  }

  void _onMsg(Map<String, dynamic> d) {
    switch (d['type']) {
      case 'command_long':
        if (d['command'] == 42429) {
          final p = (d['p1'] as double).round();
          setState(() {
            if (p == 16777215) {
              _accelPos = null;
              _accelMsg = 'Accelerometer calibration successful. Reboot the FC.';
            } else if (p == 16777216) {
              _accelPos = null;
              _accelMsg = 'Accelerometer calibration FAILED. Try again, hold each position still.';
            } else {
              _accelPos = p;
              _accelMsg = '';
            }
          });
        }
        break;
      case 'command_ack':
        setState(() => _lastAck[d['command'] as int] = d['result'] as int);
        break;
      case 'rc_channels':
        if (_rcCal) {
          final ch = d['chans'] as List;
          setState(() {
            for (int i = 0; i < 16; i++) {
              final v = ch[i] as int;
              if (v < 700 || v > 2300) continue; // 0 / 65535 = channel not present
              if (v < _rcMin[i]) _rcMin[i] = v;
              if (v > _rcMax[i]) _rcMax[i] = v;
            }
          });
        }
        break;
      case 'mag_cal_progress':
        if (_magPct == null) break; // not started from here
        final step = d['status'] == 3 ? 'Step 2 of 2' : 'Step 1 of 2';
        setState(() {
          _magPct = d['pct'] as int;
          _magAttempt = d['attempt'] as int;
          _magMask = List<int>.from(d['mask'] as List);
          _magMsg = '$step${_magAttempt > 1 ? ' · attempt $_magAttempt' : ''}: keep rotating the drone slowly '
              'until every dot is green (nose up/down, each side, upside down)…';
        });
        break;
      case 'mag_cal_report':
        if (_magPct == null) break; // stale report from an earlier run
        final ok = d['status'] == 4;
        if (ok) {
          _magStreams(false);
          setState(() {
            _magPct = null;
            _magDone = d;
            _magFail = null;
            _magMsg = 'Compass ${d['compass']} calibrated (fitness ${(d['fitness'] as double).toStringAsFixed(1)})'
                '${d['autosaved'] == 1 ? ', saved' : ''}. Reboot the FC.';
          });
        } else if (_magRetry) {
          // the FC holds the failed result briefly, then starts the next attempt by itself
          setState(() {
            _magFail = d;
            _magFailCov = MagCoverage.count(_magMask);
            _magMsg = 'Attempt ${_magAttempt == 0 ? 1 : _magAttempt} failed: ${_magStatusText(d['status'] as int)}. '
                'Retrying, keep rotating…';
          });
        } else {
          _magStreams(false);
          setState(() {
            _magPct = null;
            _magFail = d;
            _magFailCov = MagCoverage.count(_magMask);
            _magMsg = 'Compass calibration failed: ${_magStatusText(d['status'] as int)}.';
          });
        }
        break;
    }
  }

  // ───────────────────────────────── layout ──────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([params, st]),
      builder: (context, _) => Scaffold(
        backgroundColor: GcsUi.bg,
        body: SafeArea(
          child: Row(children: [
            _nav(),
            Expanded(
              child: Column(children: [
                _topBar(),
                if (params.needsReboot.isNotEmpty) _rebootBanner(),
                if (st.connected && (!st.isArduPilot || !st.isCopter)) _vehicleBanner(),
                Expanded(
                  child: _sections[_sel].title == 'Parameters'
                      ? _parametersPage()
                      : SingleChildScrollView(
                          key: ValueKey(_sel), // each page starts at the top
                          padding: const EdgeInsets.fromLTRB(24, 8, 24, 32),
                          child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 900),
                              child: _page(),
                            ),
                          ),
                        ),
                ),
              ]),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _nav() {
    return Container(
      width: 220,
      decoration: const BoxDecoration(
        color: Color(0xFF0D1420),
        border: Border(right: BorderSide(color: GcsUi.stroke)),
      ),
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
          child: Row(children: [
            IconButton(
              icon: const Icon(Icons.arrow_back, color: Colors.white),
              onPressed: () => Navigator.pop(context),
              tooltip: 'Back to flight',
            ),
            ClipRRect(
              borderRadius: BorderRadius.circular(9),
              child: Image.asset('assets/logo.png', width: 36, height: 36),
            ),
            const SizedBox(width: 10),
            const Text('Setup',
                style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w800)),
          ]),
        ),
        Expanded(
          child: ListView.builder(
            itemCount: _sections.length,
            itemBuilder: (_, i) {
              final s = _sections[i];
              final sel = i == _sel;
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                child: Material(
                  color: sel ? GcsUi.accent.withValues(alpha: 0.13) : Colors.transparent,
                  borderRadius: BorderRadius.circular(10),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => setState(() => _sel = i),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                      child: Row(children: [
                        Icon(s.icon, size: 20, color: sel ? GcsUi.accent : GcsUi.muted),
                        const SizedBox(width: 12),
                        Text(s.title,
                            style: TextStyle(
                                color: sel ? Colors.white : const Color(0xFFC9D1DC),
                                fontWeight: sel ? FontWeight.w700 : FontWeight.w500)),
                      ]),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ]),
    );
  }

  Widget _topBar() {
    final connected = link.isConnected && st.linkAlive;
    return Container(
      padding: const EdgeInsets.fromLTRB(24, 14, 16, 10),
      child: Row(children: [
        Text(_sections[_sel].title,
            style: const TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.w800)),
        const SizedBox(width: 16),
        StatusPill(connected ? link.linkName : 'Not connected',
            connected ? GcsUi.ok : GcsUi.danger, icon: connected ? Icons.link : Icons.link_off),
        const SizedBox(width: 8),
        if (st.armed) const StatusPill('ARMED', GcsUi.danger, icon: Icons.warning_amber),
        const Spacer(),
        if (params.loading) ...[
          SizedBox(
            width: 160,
            child: LinearProgressIndicator(
              value: params.total == 0 ? null : params.progress,
              backgroundColor: GcsUi.stroke,
              color: GcsUi.accent,
              minHeight: 6,
              borderRadius: BorderRadius.circular(3),
            ),
          ),
          const SizedBox(width: 10),
          Text('${params.received}/${params.total == 0 ? '?' : params.total}',
              style: const TextStyle(color: GcsUi.muted)),
          const SizedBox(width: 12),
        ] else if (params.total > 0) ...[
          Text('${params.received}/${params.total} params',
              style: const TextStyle(color: GcsUi.muted)),
          const SizedBox(width: 8),
        ],
        IconButton(
          tooltip: 'Reload parameters from FC',
          icon: const Icon(Icons.refresh, color: Colors.white),
          onPressed: connected && !params.loading ? params.loadAll : null,
        ),
        const SizedBox(width: 4),
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(
              foregroundColor: GcsUi.warn, side: BorderSide(color: GcsUi.warn.withValues(alpha: 0.5))),
          icon: const Icon(Icons.restart_alt, size: 18),
          label: const Text('Reboot FC'),
          onPressed: connected && !st.armed ? _confirmReboot : null,
        ),
      ]),
    );
  }

  Widget _vehicleBanner() => Container(
        margin: const EdgeInsets.fromLTRB(24, 0, 24, 10),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: GcsUi.warn.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: GcsUi.warn.withValues(alpha: 0.5)),
        ),
        child: Row(children: [
          const Icon(Icons.info_outline, color: GcsUi.warn, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
                st.isArduPilot
                    ? 'Connected to ${st.firmwareLabel}. These pages are made for ArduCopter: '
                        'Parameters, Backup, Radio and Calibration work, but Frame, Flight modes and '
                        'Motor test may not match this vehicle.'
                    : 'This FC is not running ArduPilot. Setup pages will not work.',
                style: const TextStyle(color: Colors.white)),
          ),
        ]),
      );

  Widget _rebootBanner() => Container(
        margin: const EdgeInsets.fromLTRB(24, 0, 24, 10),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          color: GcsUi.warn.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: GcsUi.warn.withValues(alpha: 0.5)),
        ),
        child: Row(children: [
          const Icon(Icons.info_outline, color: GcsUi.warn),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
                'Reboot the flight controller to apply: ${params.needsReboot.take(6).join(', ')}'
                '${params.needsReboot.length > 6 ? '…' : ''}',
                style: const TextStyle(color: Colors.white)),
          ),
          ElevatedButton(
            style: setupButton(GcsUi.warn),
            onPressed: st.armed ? null : _confirmReboot,
            child: const Text('REBOOT NOW'),
          ),
        ]),
      );

  Future<void> _confirmReboot() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: const Color(0xFF111826),
        title: const Text('Reboot flight controller?', style: TextStyle(color: Colors.white)),
        content: const Text(
            'The link drops for a few seconds and the app reconnects by itself.',
            style: TextStyle(color: GcsUi.muted)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          ElevatedButton(
              style: setupButton(GcsUi.warn),
              onPressed: () => Navigator.pop(c, true),
              child: const Text('REBOOT')),
        ],
      ),
    );
    if (ok != true) return;
    link.rebootFc();
    params.clearRebootFlag();
    if (mounted) setupToast(context, 'Rebooting FC… parameters reload when it is back');
    // reload parameters once the FC is talking again
    Future.delayed(const Duration(seconds: 12), () {
      if (link.isConnected) params.loadAll();
    });
  }

  /// Index of a page by its title (keeps links right when pages are added).
  int _idx(String title) => _sections.indexWhere((s) => s.title == title);

  Widget _page() {
    switch (_sections[_sel].title) {
      case 'Overview':
        return _overview();
      case 'Frame':
        return _frame();
      case 'Calibration':
        return _calibration();
      case 'Radio':
        return _radio();
      case 'Sensors':
        return _sensors();
      case 'Ports':
        return _ports();
      case 'Flight modes':
        return _flightModes();
      case 'Failsafe':
        return _failsafe();
      case 'Motor test':
        return _motorTest();
      case 'Backup':
        return _backupPage();
    }
    return const SizedBox();
  }

  // ───────────────────────────────── pages ───────────────────────────────────

  Widget _overview() {
    final fc = params['FRAME_CLASS'];
    return Column(children: [
      SetupCard(
        title: 'Flight controller',
        icon: Icons.memory,
        child: Wrap(spacing: 10, runSpacing: 10, children: [
          StatusPill(st.firmwareLabel, st.isArduPilot && st.isCopter ? GcsUi.accent : GcsUi.warn,
              icon: Icons.memory),
          if (st.boardId != null)
            StatusPill(st.isCustomH743 ? 'Board: custom H743' : (st.boardId == 0 ? 'Simulator (SITL)' : 'Board id ${st.boardId}'), GcsUi.muted),
          StatusPill('Mode ${st.mode}', GcsUi.accent),
          StatusPill(st.armed ? 'Armed' : 'Disarmed', st.armed ? GcsUi.danger : GcsUi.ok),
          StatusPill('GPS ${st.gpsLabel}', st.fixType >= 3 ? GcsUi.ok : GcsUi.warn),
          StatusPill('${st.voltage.toStringAsFixed(1)} V', GcsUi.muted),
          StatusPill(
              fc == null ? 'Frame ?' : (fc == 0 ? 'Frame NOT SET' : 'Frame ${_frameName()}'),
              fc == null || fc == 0 ? GcsUi.danger : GcsUi.ok),
        ]),
      ),
      SetupCard(
        title: 'Sensor health',
        subtitle: 'From the FC\'s SYS_STATUS. Grey = not fitted.',
        icon: Icons.health_and_safety_outlined,
        child: _sensorGrid(),
      ),
      if (st.hasRadio)
        SetupCard(
          title: 'Telemetry radio',
          subtitle: 'LoRa link quality (RADIO_STATUS)',
          icon: Icons.settings_input_antenna,
          child: Wrap(spacing: 10, runSpacing: 10, children: [
            StatusPill('Ground hears ${st.radioRssi!.toStringAsFixed(0)} dBm', _rssiColor(st.radioRssi!)),
            StatusPill('Drone hears ${st.radioRemRssi!.toStringAsFixed(0)} dBm', _rssiColor(st.radioRemRssi!)),
            StatusPill('Air buffer ${st.radioTxbuf}% free', st.radioTxbuf > 50 ? GcsUi.ok : GcsUi.warn),
          ]),
        ),
      SetupCard(
        title: 'Setup checklist',
        icon: Icons.checklist,
        child: Column(children: [
          _check('Frame class & type', fc != null && fc != 0, _idx('Frame')),
          _check('Accelerometer calibrated', (params['INS_ACCOFFS_X'] ?? 0) != 0 || (params['INS_ACCSCAL_X'] ?? 1) != 1, _idx('Calibration')),
          _check('Radio calibrated', _rcCalibrated, _idx('Radio')),
          _check('Compass calibrated', (params['COMPASS_OFS_X'] ?? 0) != 0, _idx('Calibration'),
              optional: (params['COMPASS_USE'] ?? 1) == 0),
          _check('Barometer detected', st.sensorOk(8) == true, _idx('Sensors')),
          _check('Flight modes set', params['FLTMODE1'] != null, _idx('Flight modes')),
          _check('Failsafes configured', (params['FS_THR_ENABLE'] ?? 0) != 0, _idx('Failsafe')),
        ]),
      ),
    ]);
  }

  Color _rssiColor(double dbm) => dbm > -90 ? GcsUi.ok : (dbm > -110 ? GcsUi.warn : GcsUi.danger);

  Widget _check(String text, bool done, int page, {bool optional = false}) => ListTile(
        dense: true,
        contentPadding: EdgeInsets.zero,
        leading: Icon(done ? Icons.check_circle : (optional ? Icons.remove_circle_outline : Icons.radio_button_unchecked),
            color: done ? GcsUi.ok : (optional ? GcsUi.muted : GcsUi.warn)),
        title: Text(text, style: const TextStyle(color: Colors.white)),
        trailing: TextButton(onPressed: () => setState(() => _sel = page), child: const Text('Open')),
      );

  Widget _sensorGrid() {
    const sensors = {
      1: 'Gyro', 2: 'Accel', 4: 'Compass', 8: 'Barometer', 32: 'GPS',
      65536: 'RC receiver', 2097152: 'AHRS', 33554432: 'Battery', 268435456: 'Pre-arm',
    };
    if (st.sensorsPresent == 0) {
      return const Text('Waiting for SYS_STATUS…', style: TextStyle(color: GcsUi.muted));
    }
    return Wrap(
      spacing: 10,
      runSpacing: 10,
      children: sensors.entries.map((e) {
        final ok = st.sensorOk(e.key);
        return StatusPill(
          e.value,
          ok == null ? GcsUi.muted : (ok ? GcsUi.ok : GcsUi.danger),
          icon: ok == null ? Icons.remove : (ok ? Icons.check : Icons.close),
        );
      }).toList(),
    );
  }

  String _frameName() {
    final c = (params['FRAME_CLASS'] ?? 0).round();
    final t = (params['FRAME_TYPE'] ?? 0).round();
    const cls = {1: 'Quad', 2: 'Hexa', 3: 'Octa', 4: 'OctaQuad', 5: 'Y6', 7: 'Tri'};
    const typ = {0: '+', 1: 'X', 2: 'V', 3: 'H'};
    return '${cls[c] ?? 'class $c'} ${c == 7 || c == 5 ? '' : (typ[t] ?? 'type $t')}'.trim();
  }

  // ── Frame
  Widget _frame() {
    final c = (params['FRAME_CLASS'] ?? 0).round();
    final t = (params['FRAME_TYPE'] ?? 1).round();
    return Column(children: [
      SetupCard(
        title: 'Frame class',
        subtitle: 'How many motors and how they are arranged.',
        icon: Icons.toys_outlined,
        child: params['FRAME_CLASS'] == null
            ? ParamMissing('FRAME_CLASS', params)
            : Wrap(spacing: 12, runSpacing: 12, children: [
                for (final e in {1: 'Quad', 2: 'Hexa', 3: 'Octa', 5: 'Y6', 7: 'Tri'}.entries)
                  _choiceCard(e.value, c == e.key, () => writeParam(context, params, 'FRAME_CLASS', e.key.toDouble()),
                      preview: _FramePainter(e.key, e.key == 1 || e.key == 2 ? 1 : 0, small: true)),
              ]),
      ),
      if (c != 5 && c != 7)
        SetupCard(
          title: 'Frame type',
          subtitle: 'X is the usual layout for quads.',
          icon: Icons.open_with,
          child: params['FRAME_TYPE'] == null
              ? ParamMissing('FRAME_TYPE', params)
              : Wrap(spacing: 12, runSpacing: 12, children: [
                  for (final e in {1: 'X', 0: 'Plus +', 2: 'V', 3: 'H'}.entries)
                    _choiceCard(e.value, t == e.key, () => writeParam(context, params, 'FRAME_TYPE', e.key.toDouble()),
                        preview: _FramePainter(c == 0 ? 1 : c, e.key, small: true)),
                ]),
        ),
      SetupCard(
        title: 'Motor layout',
        subtitle: 'Top view, nose up. Number = ESC/motor output, letter = motor test button. '
            'Orange spins clockwise, blue counter-clockwise.',
        icon: Icons.grid_view,
        child: Center(
          child: SizedBox(
            width: 340,
            height: 340,
            child: CustomPaint(painter: _FramePainter(c == 0 ? 1 : c, t)),
          ),
        ),
      ),
    ]);
  }

  Widget _choiceCard(String label, bool sel, VoidCallback onTap, {CustomPainter? preview}) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: sel ? null : onTap,
      child: Container(
        width: 130,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: sel ? GcsUi.accent.withValues(alpha: 0.12) : const Color(0xFF0B1220),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: sel ? GcsUi.accent : GcsUi.stroke, width: sel ? 2 : 1),
        ),
        child: Column(children: [
          if (preview != null) SizedBox(width: 80, height: 80, child: CustomPaint(painter: preview)),
          const SizedBox(height: 8),
          Text(label,
              style: TextStyle(color: sel ? GcsUi.accent : Colors.white, fontWeight: FontWeight.w700)),
        ]),
      ),
    );
  }

  // ── Calibration
  Widget _calibration() {
    final disarmed = link.isConnected && !st.armed;
    const posText = {
      1: ('LEVEL', 'Place the drone level on a flat surface.'),
      2: ('LEFT SIDE DOWN', 'Roll it so the left side points to the ground.'),
      3: ('RIGHT SIDE DOWN', 'Roll it so the right side points to the ground.'),
      4: ('NOSE DOWN', 'Point the nose straight down.'),
      5: ('NOSE UP', 'Point the nose straight up (tail down).'),
      6: ('UPSIDE DOWN', 'Turn it on its back.'),
    };
    final recent = st.messages.take(4).map((m) => m.text).join('\n');
    return Column(children: [
      SetupCard(
        title: 'Accelerometer',
        subtitle: '6 positions. Hold each one still, then press the button.',
        icon: Icons.screen_rotation,
        trailing: _accelPos == null
            ? ElevatedButton(
                style: setupButton(GcsUi.accent),
                onPressed: disarmed
                    ? () {
                        setState(() => _accelMsg = 'Starting…');
                        link.sendCommand(241, p5: 1);
                      }
                    : null,
                child: const Text('START'))
            : OutlinedButton(
                onPressed: () => setState(() {
                      _accelPos = null;
                      _accelMsg = 'Stopped. Reboot the FC to cancel the calibration on its side.';
                    }),
                child: const Text('Stop')),
        child: _accelPos != null
            ? Row(children: [
                SizedBox(
                    width: 120,
                    height: 120,
                    child: CustomPaint(painter: _PosePainter(_accelPos!))),
                const SizedBox(width: 20),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('Step $_accelPos of 6 · ${posText[_accelPos]?.$1 ?? ''}',
                        style: const TextStyle(color: GcsUi.accent, fontSize: 18, fontWeight: FontWeight.w800)),
                    const SizedBox(height: 6),
                    Text(posText[_accelPos]?.$2 ?? '', style: const TextStyle(color: Colors.white)),
                    const SizedBox(height: 14),
                    ElevatedButton.icon(
                      style: setupButton(GcsUi.ok),
                      icon: const Icon(Icons.check),
                      label: const Text('IN POSITION'),
                      onPressed: () => link.sendCommand(42429, p1: _accelPos!.toDouble()),
                    ),
                  ]),
                ),
              ])
            : Text(
                _accelMsg.isNotEmpty
                    ? _accelMsg
                    : (disarmed ? 'Ready. Do this once on a new board and after moving the FC.' : 'Connect and disarm first.'),
                style: TextStyle(
                    color: _accelMsg.contains('FAIL') ? GcsUi.danger : (_accelMsg.contains('success') ? GcsUi.ok : GcsUi.muted))),
      ),
      SetupCard(
        title: 'Level horizon',
        subtitle: 'Quick: sets "level" with the drone sitting flat. Use after the 6-position calibration.',
        icon: Icons.horizontal_rule,
        trailing: ElevatedButton(
            style: setupButton(GcsUi.accent, filled: false),
            onPressed: disarmed ? () => link.sendCommand(241, p5: 2) : null,
            child: const Text('CALIBRATE LEVEL')),
        child: Text(
            'Current attitude: roll ${st.roll.toStringAsFixed(1)}°, pitch ${st.pitch.toStringAsFixed(1)}°'
            '${_ackNote(241)}',
            style: const TextStyle(color: GcsUi.muted)),
      ),
      SetupCard(
        title: 'Compass',
        subtitle: 'Onboard calibration. Rotate the drone through every direction until all dots are green. '
            'Away from metal, laptops and USB cables.',
        icon: Icons.explore,
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          if (_magPct != null)
            TextButton(
                onPressed: () {
                  link.sendCommand(42426); // cancel
                  _magStreams(false);
                  setState(() {
                    _magPct = null;
                    _magMsg = 'Cancelled.';
                  });
                },
                child: const Text('Cancel')),
          const SizedBox(width: 8),
          ElevatedButton(
              style: setupButton(GcsUi.accent),
              onPressed: disarmed && _magPct == null
                  ? () {
                      setState(() {
                        _magPct = 0;
                        _magAttempt = 0;
                        _magMask = null;
                        _magFail = null;
                        _magDone = null;
                        _lastAck.remove(42424);
                        _magMsg = 'Starting…';
                      });
                      // the app's stream setup doesn't include EXTRA3, so ask for the
                      // calibration messages directly (works on every port)
                      _magStreams(true);
                      // mask 0 = all compasses, p2 = retry on failure, autosave on, no delay, no autoreboot
                      link.sendCommand(42424, p1: 0, p2: _magRetry ? 1 : 0, p3: 1, p4: 0, p5: 0);
                    }
                  : null,
              child: const Text('START')),
        ]),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Wrap(spacing: 24, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
            Row(mainAxisSize: MainAxisSize.min, children: [
              const Text('Fitness  ', style: TextStyle(color: GcsUi.muted)),
              ParamDropdown(
                  params,
                  'COMPASS_CAL_FIT',
                  const {
                    4: 'Very strict (4)',
                    8: 'Strict (8)',
                    16: 'Default (16)',
                    32: 'Relaxed (32)',
                    64: 'Very relaxed (64)',
                  },
                  width: 200),
            ]),
            Row(mainAxisSize: MainAxisSize.min, children: [
              Switch(
                  value: _magRetry,
                  activeThumbColor: GcsUi.accent,
                  onChanged: _magPct == null ? (v) => setState(() => _magRetry = v) : null),
              const Text('Retry automatically after a failed attempt', style: TextStyle(color: GcsUi.muted)),
            ]),
          ]),
          const SizedBox(height: 12),
          if (_magPct != null) ...[
            LinearProgressIndicator(
                value: _magPct! / 100,
                minHeight: 10,
                backgroundColor: GcsUi.stroke,
                color: GcsUi.accent,
                borderRadius: BorderRadius.circular(5)),
            const SizedBox(height: 8),
          ],
          Text(
              _magMsg.isNotEmpty
                  ? '$_magMsg${_magPct != null ? '  ($_magPct%)' : ''}'
                  : (st.sensorOk(4) == null ? 'No compass detected on this FC.' : 'Ready.'),
              style: TextStyle(
                  color: _magDone != null && _magPct == null
                      ? GcsUi.ok
                      : (_magPct == null && _magMsg.contains('fail') ? GcsUi.danger : GcsUi.muted))),
          if (_magPct != null || _magMask != null) ...[
            const SizedBox(height: 10),
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              MagCoverage(mask: _magMask),
              const SizedBox(width: 16),
              Expanded(
                child: Text(
                    'Coverage ${MagCoverage.count(_magMask)}/80\n\n'
                    'Each dot is a direction the compass must see. Green = done. '
                    'Turn the drone so the grey dots turn green: nose down, nose up, '
                    'left side down, right side down, upside down, with slow full turns in each.',
                    style: const TextStyle(color: GcsUi.muted, height: 1.4)),
              ),
            ]),
          ],
          if (_magFail != null) ...[
            const SizedBox(height: 10),
            Text('Last failed attempt: ${_magStatusText(_magFail!['status'] as int)}',
                style: const TextStyle(color: GcsUi.danger, fontWeight: FontWeight.w600)),
            _magReportLine(_magFail!, failed: true),
            Text(_magAdvice(_magFail!), style: const TextStyle(color: GcsUi.muted, height: 1.4)),
          ],
          if (_magDone != null && _magPct == null) _magReportLine(_magDone!, failed: false),
          if (_lastAck[42424] != null && _lastAck[42424] != 0)
            Text('FC: start ${_ackText[_lastAck[42424]]}'
                '${(params['COMPASS_USE'] ?? 1) == 0 ? ' (COMPASS_USE is 0: the compass is switched off)' : ''}',
                style: const TextStyle(color: GcsUi.danger)),
        ]),
      ),
      SetupCard(
        title: 'Barometer',
        subtitle: 'Re-zero altitude at the current spot (ground pressure).',
        icon: Icons.speed,
        trailing: ElevatedButton(
            style: setupButton(GcsUi.accent, filled: false),
            onPressed: disarmed ? () => link.sendCommand(241, p3: 1) : null,
            child: const Text('ZERO BARO')),
        child: Text(
            st.sensorOk(8) == null
                ? 'No barometer detected. Enable your external baro on the Sensors page.'
                : 'Barometer ${st.sensorOk(8)! ? 'healthy' : 'UNHEALTHY'} · relative alt ${st.relAlt.toStringAsFixed(1)} m'
                    '${_ackNote(241)}',
            style: TextStyle(color: st.sensorOk(8) == false ? GcsUi.danger : GcsUi.muted)),
      ),
      if (recent.isNotEmpty)
        SetupCard(
          title: 'FC messages',
          icon: Icons.chat_bubble_outline,
          child: Text(recent, style: const TextStyle(color: Color(0xFFC9D1DC), height: 1.5)),
        ),
      if (_calMsg.isNotEmpty) Text(_calMsg),
    ]);
  }

  /// MAG_CAL_PROGRESS (191) / MAG_CAL_REPORT (192) on or back to the FC default.
  void _magStreams(bool on) {
    if (!link.isConnected) return;
    link.setMessageRate(191, on ? 4 : 0);
    // a failed attempt is only held ~0.5 s before the FC retries, so poll the report fast
    // (the FC sends nothing for 192 while an attempt is still running)
    link.setMessageRate(192, on ? 5 : 0);
  }

  static String _magStatusText(int s) => const {
        5: 'failed',
        6: 'bad orientation (COMPASS_ORIENT does not match the board)',
        7: 'bad field strength (magnetic interference nearby)',
        8: 'offsets too large (interference on the drone, or COMPASS_OFFS_MAX too low)',
        9: 'bad scaling (distorted readings, uneven rotation)',
        10: 'readings too scattered (fit worse than COMPASS_CAL_FIT)',
      }[s] ??
      'status $s';

  /// One line of numbers from a MAG_CAL_REPORT, with the values that broke a limit marked.
  Widget _magReportLine(Map<String, dynamic> d, {required bool failed}) {
    final fit = d['fitness'] as double;
    final ofs = (d['ofs'] as List).cast<double>();
    final diag = (d['diag'] as List).cast<double>();
    final fitMax = params['COMPASS_CAL_FIT'] ?? 16;
    final ofsMax = params['COMPASS_OFFS_MAX'] ?? 1800;
    final ofsLen = math.sqrt(ofs.fold<double>(0, (a, v) => a + v * v));
    final badFit = fit > fitMax;
    final badOfs = ofs.any((v) => v.abs() > ofsMax);
    final badDiag = diag.any((v) => v < 0.2 || v > 5.0);
    TextSpan part(String t, bool bad) =>
        TextSpan(text: t, style: TextStyle(color: bad && failed ? GcsUi.danger : const Color(0xFFC9D1DC)));
    return Text.rich(TextSpan(style: const TextStyle(fontSize: 13, height: 1.5), children: [
      part('Fit ${fit.toStringAsFixed(1)} (limit ${fitMax.round()})', badFit),
      const TextSpan(text: '   ·   '),
      part('Offsets ${ofs.map((v) => v.round()).join(' / ')} (limit ±${ofsMax.round()}, length ${ofsLen.round()})', badOfs),
      const TextSpan(text: '   ·   '),
      part('Scale ${diag.map((v) => v.toStringAsFixed(2)).join(' / ')}', badDiag),
    ]));
  }

  String _magAdvice(Map<String, dynamic> d) {
    final ofs = (d['ofs'] as List).cast<double>();
    final big = ofs.any((v) => v.abs() > (params['COMPASS_OFFS_MAX'] ?? 1800) * 0.6);
    final fit = d['fitness'] as double;
    final cov = _magFailCov;
    if (cov < 60) return 'Coverage was only $cov/80: turn the drone through the grey areas too, including upside down.';
    if (big) {
      return 'Large offsets mean something on the drone or right next to it bends the field: '
          'battery leads, ESC, power wires, a USB cable or the laptop. Move the compass away from them.';
    }
    if (fit > (params['COMPASS_CAL_FIT'] ?? 16)) {
      return 'The readings are noisy but the offsets look sane. Rotate more slowly and evenly, '
          'or choose Relaxed (32) for this compass.';
    }
    return 'Try again away from metal and electronics.';
  }

  String _ackNote(int cmd) {
    final r = _lastAck[cmd];
    return r == null ? '' : '\nLast command: ${_ackText[r] ?? 'result $r'}';
  }

  // ── Backup / restore
  Future<void> _loadBackups() async {
    try {
      final d = await ParamBackups.dir();
      final l = await ParamBackups.list();
      if (!mounted) return;
      setState(() {
        _backupDir = d.path;
        _backups = l;
      });
    } catch (e) {
      if (mounted) setState(() => _backups = []);
    }
  }

  Future<void> _saveBackup() async {
    setState(() => _bkBusy = true);
    final name = _bkName.text.trim().isEmpty
        ? 'backup_${ParamBackups.stamp(DateTime.now())}'
        : _bkName.text.trim();
    try {
      final f = await ParamBackups.save(Map.of(params.values), name);
      _bkName.clear();
      if (mounted) setupToast(context, 'Saved ${params.values.length} parameters to ${f.uri.pathSegments.last}');
    } catch (e) {
      if (mounted) setupToast(context, 'Could not save: $e', ok: false);
    }
    if (!mounted) return;
    setState(() => _bkBusy = false);
    _loadBackups();
  }

  String _ago(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 1) return 'just now';
    if (d.inHours < 1) return '${d.inMinutes} min ago';
    if (d.inDays < 1) return '${d.inHours} h ago';
    return '${d.inDays} days ago';
  }

  Widget _backupPage() {
    if (_backups == null) {
      _loadBackups();
    }
    final ready = params.complete && link.isConnected;
    return Column(children: [
      SetupCard(
        title: 'Save a backup',
        subtitle: 'Saves every setting on the FC to a file. Keep one before big changes and after setup is done. '
            'An automatic backup is also made when the app connects (at most every 12 h).',
        icon: Icons.save_outlined,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(
              child: TextField(
                controller: _bkName,
                style: const TextStyle(color: Colors.white),
                decoration: InputDecoration(
                  hintText: 'Name (optional), e.g. before_tuning',
                  hintStyle: const TextStyle(color: GcsUi.muted),
                  isDense: true,
                  filled: true,
                  fillColor: const Color(0xFF0B1220),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
                ),
                onSubmitted: (_) => ready && !_bkBusy ? _saveBackup() : null,
              ),
            ),
            const SizedBox(width: 12),
            ElevatedButton.icon(
              style: setupButton(GcsUi.accent),
              onPressed: ready && !_bkBusy ? _saveBackup : null,
              icon: const Icon(Icons.save, size: 18),
              label: Text(_bkBusy ? 'SAVING…' : 'SAVE BACKUP'),
            ),
          ]),
          const SizedBox(height: 10),
          Text(
              ready
                  ? '${params.values.length} parameters loaded from the FC.'
                  : 'Waiting for the full parameter list (${params.received}/${params.total})…',
              style: const TextStyle(color: GcsUi.muted, fontSize: 12.5)),
        ]),
      ),
      SetupCard(
        title: 'Saved backups',
        subtitle: _backupDir.isEmpty ? null : 'Folder: $_backupDir',
        icon: Icons.folder_outlined,
        trailing: (Platform.isLinux || Platform.isWindows) && _backupDir.isNotEmpty
            ? TextButton.icon(
                onPressed: () => Process.run(Platform.isWindows ? 'explorer' : 'xdg-open', [_backupDir]),
                icon: const Icon(Icons.open_in_new, size: 16),
                label: const Text('Open folder'))
            : null,
        child: _backups == null
            ? const Text('Loading…', style: TextStyle(color: GcsUi.muted))
            : _backups!.isEmpty
                ? const Text('No backups yet.', style: TextStyle(color: GcsUi.muted))
                : Column(children: [
                    for (final b in _backups!)
                      Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        decoration: BoxDecoration(
                          color: const Color(0xFF0B1220),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: GcsUi.stroke),
                        ),
                        child: Row(children: [
                          Icon(b.isAuto ? Icons.schedule : Icons.description_outlined,
                              color: b.isAuto ? GcsUi.muted : GcsUi.accent, size: 20),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Text(b.name,
                                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
                              Text('${_ago(b.time)} · ${b.count} parameters${b.isAuto ? ' · automatic' : ''}',
                                  style: const TextStyle(color: GcsUi.muted, fontSize: 12)),
                            ]),
                          ),
                          OutlinedButton(
                            style: setupButton(GcsUi.accent, filled: false),
                            onPressed: ready ? () => _restoreDialog(b) : null,
                            child: const Text('COMPARE / RESTORE'),
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            tooltip: 'Delete',
                            icon: const Icon(Icons.delete_outline, color: GcsUi.muted),
                            onPressed: () => _deleteBackup(b),
                          ),
                        ]),
                      ),
                  ]),
      ),
    ]);
  }

  Future<void> _deleteBackup(ParamBackupFile b) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: const Color(0xFF111826),
        title: const Text('Delete backup?', style: TextStyle(color: Colors.white)),
        content: Text(b.name, style: const TextStyle(color: GcsUi.muted)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          TextButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Delete', style: TextStyle(color: GcsUi.danger))),
        ],
      ),
    );
    if (yes != true) return;
    try {
      await b.file.delete();
    } catch (_) {}
    _loadBackups();
  }

  Future<void> _restoreDialog(ParamBackupFile b) async {
    final Map<String, double> data;
    try {
      data = await ParamBackups.read(b.file);
    } catch (e) {
      setupToast(context, 'Could not read ${b.name}: $e', ok: false);
      return;
    }
    if (!mounted) return;
    final changes = ParamBackups.diff(data, params.values);
    final writable = changes.where((c) => c.current != null).toList();
    final missing = changes.where((c) => c.current == null).toList();
    int done = 0;
    final failed = <String>[];
    bool writing = false, finished = false;

    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (c) => StatefulBuilder(builder: (c, setD) {
        Future<void> write() async {
          setD(() => writing = true);
          for (final ch in writable) {
            final got = await params.set(ch.id, ch.backup);
            if (got == null) failed.add(ch.id);
            done++;
            setD(() {});
            if (!link.isConnected) break;
          }
          if (done > failed.length) params.markReboot('restored backup');
          setD(() {
            writing = false;
            finished = true;
          });
        }

        return AlertDialog(
          backgroundColor: const Color(0xFF111826),
          title: Text('Restore "${b.name}"', style: const TextStyle(color: Colors.white)),
          content: SizedBox(
            width: 620,
            height: 420,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(
                  writable.isEmpty
                      ? 'The FC already matches this backup.'
                      : '${writable.length} settings differ from the FC. Writing changes them to the backup values:',
                  style: const TextStyle(color: Colors.white)),
              if (missing.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                      '${missing.length} settings in the backup do not exist on the FC right now '
                      '(a feature is turned off). If you turn it on and reboot, restore again to fill them in.',
                      style: const TextStyle(color: GcsUi.warn, fontSize: 12.5)),
                ),
              const SizedBox(height: 10),
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                      color: const Color(0xFF0B1220), borderRadius: BorderRadius.circular(10)),
                  child: ListView(padding: const EdgeInsets.all(10), children: [
                    for (final ch in writable)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: Row(children: [
                          Expanded(
                              child: Text(ch.id,
                                  style: TextStyle(
                                      color: failed.contains(ch.id) ? GcsUi.danger : Colors.white,
                                      fontFamily: 'monospace',
                                      fontSize: 13))),
                          Text(ParamBackups.fmt(ch.current!),
                              style: const TextStyle(color: GcsUi.muted, fontFamily: 'monospace', fontSize: 13)),
                          const Padding(
                            padding: EdgeInsets.symmetric(horizontal: 8),
                            child: Icon(Icons.arrow_forward, size: 14, color: GcsUi.muted),
                          ),
                          SizedBox(
                            width: 110,
                            child: Text(ParamBackups.fmt(ch.backup),
                                style: const TextStyle(
                                    color: GcsUi.accent, fontFamily: 'monospace', fontSize: 13)),
                          ),
                        ]),
                      ),
                  ]),
                ),
              ),
              const SizedBox(height: 10),
              if (writing || finished) ...[
                LinearProgressIndicator(
                    value: writable.isEmpty ? 1 : done / writable.length,
                    minHeight: 8,
                    backgroundColor: GcsUi.stroke,
                    color: failed.isEmpty ? GcsUi.accent : GcsUi.warn,
                    borderRadius: BorderRadius.circular(4)),
                const SizedBox(height: 6),
                Text(
                    finished
                        ? (failed.isEmpty
                            ? 'Done: wrote ${done - failed.length} settings. Reboot the FC to apply everything.'
                            : 'Wrote ${done - failed.length}, ${failed.length} did not answer (red). Try again.')
                        : 'Writing $done / ${writable.length}…',
                    style: TextStyle(color: failed.isEmpty ? GcsUi.muted : GcsUi.warn)),
              ],
            ]),
          ),
          actions: [
            TextButton(
                onPressed: writing ? null : () => Navigator.pop(c),
                child: Text(finished ? 'Close' : 'Cancel')),
            if (!finished)
              ElevatedButton(
                style: setupButton(GcsUi.warn),
                onPressed: writing || writable.isEmpty || st.armed ? null : write,
                child: Text(st.armed ? 'DISARM FIRST' : 'WRITE ${writable.length} CHANGES'),
              ),
          ],
        );
      }),
    );
  }

  // ── Radio (RC calibration)
  bool get _rcCalibrated {
    for (int c = 1; c <= 4; c++) {
      final mn = params['RC${c}_MIN'], mx = params['RC${c}_MAX'];
      if (mn == null || mx == null) return false;
      if (mn == 1100 && mx == 1900) return false; // still ArduPilot defaults
    }
    return true;
  }

  int _rcMap(String p, int def) => (params[p] ?? def).round();

  Map<int, String> get _rcRoles {
    final r = <int, String>{
      _rcMap('RCMAP_ROLL', 1): 'Roll',
      _rcMap('RCMAP_PITCH', 2): 'Pitch',
      _rcMap('RCMAP_THROTTLE', 3): 'Throttle',
      _rcMap('RCMAP_YAW', 4): 'Yaw',
    };
    r.putIfAbsent(_rcMap('FLTMODE_CH', 5), () => 'Flight mode');
    return r;
  }

  void _rcStart() {
    setState(() {
      for (int i = 0; i < 16; i++) {
        _rcMin[i] = 9999;
        _rcMax[i] = 0;
      }
      _rcCal = true;
    });
  }

  Future<void> _rcSave() async {
    final roles = _rcRoles;
    // sticks must be centred (throttle low) so the trims are right
    for (final e in roles.entries) {
      final i = e.key - 1;
      if (i < 0 || i >= 16 || _rcMax[i] == 0) continue;
      final cur = st.rc[i], mid = (_rcMin[i] + _rcMax[i]) ~/ 2;
      if (e.value == 'Throttle' && cur > _rcMin[i] + 100) {
        setupToast(context, 'Put the throttle stick all the way DOWN, then save', ok: false);
        return;
      }
      if ((e.value == 'Roll' || e.value == 'Pitch' || e.value == 'Yaw') && (cur - mid).abs() > 120) {
        setupToast(context, 'Let go of the ${e.value.toLowerCase()} stick so it centres, then save', ok: false);
        return;
      }
    }
    setState(() => _rcSaving = true);
    final thr = _rcMap('RCMAP_THROTTLE', 3);
    int saved = 0;
    final skipped = <int>[], failed = <int>[];
    for (int ch = 1; ch <= 16; ch++) {
      final mn = _rcMin[ch - 1], mx = _rcMax[ch - 1];
      if (mx == 0 || mx - mn < 300) {
        if (ch <= 4) skipped.add(ch);
        continue; // not moved: leave as is
      }
      final role = roles[ch];
      final cur = st.rc[ch - 1];
      final trim = ch == thr
          ? mn
          : (role == 'Roll' || role == 'Pitch' || role == 'Yaw' ? cur.clamp(mn, mx) : (mn + mx) ~/ 2);
      final ok = await params.set('RC${ch}_MIN', mn.toDouble()) != null &&
          await params.set('RC${ch}_MAX', mx.toDouble()) != null &&
          await params.set('RC${ch}_TRIM', trim.toDouble()) != null;
      ok ? saved++ : failed.add(ch);
    }
    if (!mounted) return;
    setState(() {
      _rcSaving = false;
      _rcCal = false;
    });
    if (failed.isNotEmpty) {
      setupToast(context, 'FC did not confirm channel(s) ${failed.join(', ')}. Try again.', ok: false);
    } else if (skipped.isNotEmpty) {
      setupToast(context, 'Saved $saved channels. Channel(s) ${skipped.join(', ')} were not moved, so not saved.',
          ok: false);
    } else {
      setupToast(context, 'Radio calibration saved ($saved channels)');
    }
  }

  Widget _radio() {
    final roles = _rcRoles;
    final n = st.rcCount >= 4 ? st.rcCount.clamp(4, 16) : 8;
    final rssi = st.rcRssi;
    return Column(children: [
      SetupCard(
        title: 'Receiver',
        icon: Icons.settings_remote,
        trailing: StatusPill(st.hasRc ? 'Receiving' : 'No RC data', st.hasRc ? GcsUi.ok : GcsUi.danger,
            icon: st.hasRc ? Icons.check : Icons.close),
        child: Wrap(spacing: 10, runSpacing: 10, children: [
          if (st.hasRc) StatusPill('${st.rcCount} channels', GcsUi.muted),
          if (rssi != null)
            StatusPill('RC signal ${(rssi / 254 * 100).round()}%', rssi > 120 ? GcsUi.ok : GcsUi.warn),
          if (!st.hasRc)
            const Text('Turn the transmitter on. Receiver goes on SERIAL2 (RC input).',
                style: TextStyle(color: GcsUi.muted)),
        ]),
      ),
      SetupCard(
        title: 'Calibration',
        subtitle: _rcCal
            ? '1. Move both sticks to every corner, several times.  2. Flip every switch and knob end to end.  '
                '3. Let the sticks centre, throttle all the way DOWN.  4. Press SAVE.'
            : 'Teaches the FC the full range of each stick and switch. Do it once per transmitter.',
        icon: Icons.tune,
        trailing: _rcCal
            ? Row(mainAxisSize: MainAxisSize.min, children: [
                TextButton(
                    onPressed: _rcSaving ? null : () => setState(() => _rcCal = false),
                    child: const Text('Cancel')),
                const SizedBox(width: 8),
                ElevatedButton(
                    style: setupButton(GcsUi.ok),
                    onPressed: _rcSaving ? null : _rcSave,
                    child: Text(_rcSaving ? 'SAVING…' : 'SAVE')),
              ])
            : ElevatedButton(
                style: setupButton(GcsUi.accent),
                onPressed: st.hasRc && !st.armed && params.complete ? _rcStart : null,
                child: const Text('START')),
        child: Column(children: [
          for (int ch = 1; ch <= n; ch++) _rcRow(ch, roles[ch]),
          const SizedBox(height: 8),
          const Row(children: [
            _Legend(Color(0x552BD4FF), 'saved range'),
            SizedBox(width: 16),
            _Legend(Color(0x99FFB020), 'captured now'),
            SizedBox(width: 16),
            _Legend(Colors.white, 'centre (trim)'),
          ]),
        ]),
      ),
      SetupCard(
        title: 'Stick direction check',
        subtitle: 'Mode 2 transmitter. Move each stick the way shown: the number should go up or down as listed. '
            'If it goes the other way, set that channel to Reversed.',
        icon: Icons.swap_vert,
        child: Column(children: [
          for (final r in const [
            ('Roll', 'right stick → RIGHT', 'goes UP'),
            ('Pitch', 'right stick → FORWARD (up)', 'goes DOWN'),
            ('Throttle', 'left stick → UP', 'goes UP'),
            ('Yaw', 'left stick → RIGHT', 'goes UP'),
          ])
            () {
              final ch = roles.entries.firstWhere((e) => e.value == r.$1, orElse: () => const MapEntry(0, '')).key;
              if (ch == 0) return const SizedBox();
              return ParamRow(
                label: '${r.$1} (CH$ch): ${r.$2}',
                param: 'RC${ch}_REVERSED',
                help: 'value ${r.$3} · now ${st.hasRc ? st.rc[ch - 1] : '—'}',
                control: ParamDropdown(params, 'RC${ch}_REVERSED', const {0: 'Normal', 1: 'Reversed'}, width: 150),
              );
            }(),
        ]),
      ),
    ]);
  }

  Widget _rcRow(int ch, String? role) {
    final v = st.hasRc ? st.rc[ch - 1] : 0;
    final valid = v >= 700 && v <= 2300;
    final capOk = _rcCal && _rcMax[ch - 1] > 0;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(children: [
        SizedBox(
          width: 110,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('CH$ch', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
            if (role != null) Text(role, style: const TextStyle(color: GcsUi.accent, fontSize: 11.5)),
          ]),
        ),
        Expanded(
          child: SizedBox(
            height: 22,
            child: CustomPaint(
              painter: _RcBarPainter(
                value: valid ? v : null,
                min: params['RC${ch}_MIN'],
                max: params['RC${ch}_MAX'],
                trim: params['RC${ch}_TRIM'],
                capMin: capOk ? _rcMin[ch - 1] : null,
                capMax: capOk ? _rcMax[ch - 1] : null,
              ),
            ),
          ),
        ),
        SizedBox(
          width: 120,
          child: Text(
            valid
                ? (capOk ? '$v  (${_rcMin[ch - 1]}–${_rcMax[ch - 1]})' : '$v')
                : '—',
            textAlign: TextAlign.right,
            style: const TextStyle(color: Colors.white, fontFamily: 'monospace', fontSize: 12.5),
          ),
        ),
      ]),
    );
  }

  // ── Sensors
  Widget _sensors() {
    return Column(children: [
      SetupCard(title: 'Health', icon: Icons.health_and_safety_outlined, child: _sensorGrid()),
      SetupCard(
        title: 'External barometer',
        subtitle: 'Which baro chips the FC should look for on its I2C buses. Reboot after changing.',
        icon: Icons.speed,
        child: ParamBitmask(params, 'BARO_PROBE_EXT', const {
          2: 'BMP280 / BME280', 4: 'MS5611', 64: 'DPS280/310', 1024: 'BMP388/390',
          2048: 'SPL06', 8192: 'BMP581', 1: 'BMP085', 16: 'MS5637',
        }),
      ),
      SetupCard(
        title: 'Battery monitor',
        icon: Icons.battery_charging_full,
        child: Column(children: [
          ParamRow(
              label: 'Monitor',
              param: 'BATT_MONITOR',
              control: ParamDropdown(params, 'BATT_MONITOR',
                  const {0: 'Disabled', 3: 'Analog voltage only', 4: 'Analog voltage + current'})),
          ParamRow(
              label: 'Voltage multiplier',
              param: 'BATT_VOLT_MULT',
              help: 'measured ÷ shown × current value',
              control: ParamNumber(params, 'BATT_VOLT_MULT')),
          ParamRow(
              label: 'Amps per volt',
              param: 'BATT_AMP_PERVLT',
              control: ParamNumber(params, 'BATT_AMP_PERVLT', unit: 'A/V')),
          ParamRow(
              label: 'Pack capacity',
              param: 'BATT_CAPACITY',
              control: ParamNumber(params, 'BATT_CAPACITY', unit: 'mAh')),
        ]),
      ),
      SetupCard(
        title: 'GPS & compass',
        icon: Icons.gps_fixed,
        child: Column(children: [
          ParamRow(
              label: 'GPS type',
              param: params.has('GPS1_TYPE') ? 'GPS1_TYPE' : 'GPS_TYPE',
              control: ParamDropdown(params, params.has('GPS1_TYPE') ? 'GPS1_TYPE' : 'GPS_TYPE',
                  const {0: 'None', 1: 'Auto', 2: 'u-blox', 5: 'NMEA'})),
          ParamRow(
              label: 'Use compass',
              param: 'COMPASS_USE',
              control: ParamDropdown(params, 'COMPASS_USE', const {0: 'No', 1: 'Yes'}, width: 140)),
        ]),
      ),
    ]);
  }

  // ── Ports
  /// Generic ArduPilot convention (true on most boards, but check the board's docs).
  static const _portNamesGeneric = {
    1: 'usually TELEM1',
    2: 'usually TELEM2',
    3: 'usually GPS1',
    4: 'usually GPS2',
    5: 'SERIAL5',
    6: 'SERIAL6',
    7: 'SERIAL7',
    8: 'SERIAL8',
  };
  /// This project's custom H743 board.
  static const _portNamesH743 = {
    1: 'UART7 · pads J56/J57 · WiFi / Bluetooth bridge',
    2: 'USART1 · RC receiver',
    3: 'USART2 · GPS',
    4: 'USART3 · pads J37/J36 · LoRa telemetry',
    5: 'UART4 · pads J39/J38',
    6: 'SERIAL6',
  };
  Widget _ports() {
    const protocols = {
      -1: 'None', 1: 'MAVLink 1', 2: 'MAVLink 2', 5: 'GPS', 23: 'RC input (CRSF/SBUS…)',
      10: 'FrSky SPort', 4: 'FrSky D', 33: 'DJI FPV', 42: 'DisplayPort (HD OSD)', 28: 'Scripting',
    };
    const bauds = {
      9: '9600', 19: '19200', 38: '38400', 57: '57600', 115: '115200', 230: '230400',
      460: '460800', 921: '921600',
    };
    final ports = [for (int i = 1; i <= 8; i++) if (params.has('SERIAL${i}_PROTOCOL')) i];
    return SetupCard(
      title: 'Serial ports',
      subtitle: 'What each UART is used for. Reboot after changing.',
      icon: Icons.cable,
      child: ports.isEmpty
          ? ParamMissing('SERIAL1_PROTOCOL', params)
          : Column(children: [
              for (final i in ports)
                Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                      color: const Color(0xFF0B1220),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: GcsUi.stroke)),
                  child: Row(children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text('SERIAL$i',
                            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800)),
                        Text((st.isCustomH743 ? _portNamesH743 : _portNamesGeneric)[i] ?? '', style: const TextStyle(color: GcsUi.muted, fontSize: 12)),
                      ]),
                    ),
                    ParamDropdown(params, 'SERIAL${i}_PROTOCOL', protocols, width: 210),
                    const SizedBox(width: 10),
                    ParamDropdown(params, 'SERIAL${i}_BAUD', bauds, width: 120),
                  ]),
                ),
            ]),
    );
  }

  // ── Flight modes
  Widget _flightModes() {
    const pwm = ['0–1230', '1231–1360', '1361–1490', '1491–1620', '1621–1749', '1750+'];
    return Column(children: [
      SetupCard(
        title: 'Mode switch',
        subtitle: 'Current mode: ${st.mode}',
        icon: Icons.tune,
        child: ParamRow(
            label: 'Mode channel',
            param: 'FLTMODE_CH',
            control: ParamDropdown(params, 'FLTMODE_CH',
                {for (int c = 5; c <= 12; c++) c: 'Channel $c'}, width: 160)),
      ),
      SetupCard(
        title: 'Switch positions',
        icon: Icons.linear_scale,
        child: Column(children: [
          for (int i = 1; i <= 6; i++)
            ParamRow(
                label: _activeModeSlot == i ? 'Mode $i   ◀ switch is here' : 'Mode $i',
                param: 'FLTMODE$i',
                help: 'PWM ${pwm[i - 1]}',
                control: ParamDropdown(params, 'FLTMODE$i', _copterModes, width: 200)),
        ]),
      ),
    ]);
  }

  int? get _activeModeSlot {
    if (!st.hasRc) return null;
    final ch = _rcMap('FLTMODE_CH', 5);
    if (ch < 1 || ch > 18) return null;
    final v = st.rc[ch - 1];
    if (v < 700 || v > 2300) return null;
    if (v <= 1230) return 1;
    if (v <= 1360) return 2;
    if (v <= 1490) return 3;
    if (v <= 1620) return 4;
    if (v <= 1749) return 5;
    return 6;
  }

  // ── Failsafe
  Widget _failsafe() {
    const battAct = {0: 'None (warn only)', 1: 'Land', 2: 'RTL', 3: 'SmartRTL → RTL', 4: 'SmartRTL → Land'};
    return Column(children: [
      SetupCard(
        title: 'Radio failsafe',
        subtitle: 'When the RC transmitter signal is lost.',
        icon: Icons.settings_remote,
        child: Column(children: [
          ParamRow(
              label: 'Action',
              param: 'FS_THR_ENABLE',
              control: ParamDropdown(params, 'FS_THR_ENABLE', const {
                0: 'Disabled', 1: 'RTL', 2: 'Continue mission, else RTL', 3: 'Land',
                4: 'SmartRTL → RTL', 5: 'SmartRTL → Land',
              })),
          ParamRow(
              label: 'Throttle PWM trigger',
              param: 'FS_THR_VALUE',
              control: ParamNumber(params, 'FS_THR_VALUE', unit: 'µs')),
        ]),
      ),
      SetupCard(
        title: 'Battery failsafe',
        icon: Icons.battery_alert,
        child: Column(children: [
          ParamRow(label: 'Low voltage', param: 'BATT_LOW_VOLT', control: ParamNumber(params, 'BATT_LOW_VOLT', unit: 'V')),
          ParamRow(label: 'Low action', param: 'BATT_FS_LOW_ACT', control: ParamDropdown(params, 'BATT_FS_LOW_ACT', battAct)),
          ParamRow(label: 'Critical voltage', param: 'BATT_CRT_VOLT', control: ParamNumber(params, 'BATT_CRT_VOLT', unit: 'V')),
          ParamRow(label: 'Critical action', param: 'BATT_FS_CRT_ACT', control: ParamDropdown(params, 'BATT_FS_CRT_ACT', battAct)),
        ]),
      ),
      SetupCard(
        title: 'Ground station failsafe',
        subtitle: 'When the telemetry link (LoRa / WiFi) is lost.',
        icon: Icons.wifi_off,
        child: Column(children: [
          ParamRow(
              label: 'Action',
              param: 'FS_GCS_ENABLE',
              control: ParamDropdown(params, 'FS_GCS_ENABLE', const {
                0: 'Disabled', 1: 'RTL', 3: 'SmartRTL → RTL', 4: 'SmartRTL → Land', 5: 'Land',
              })),
          ParamRow(label: 'Timeout', param: 'FS_GCS_TIMEOUT', control: ParamNumber(params, 'FS_GCS_TIMEOUT', unit: 's')),
        ]),
      ),
      SetupCard(
        title: 'Return to launch',
        icon: Icons.home_outlined,
        child: Column(children: [
          ParamRow(
              label: 'RTL altitude',
              param: 'RTL_ALT',
              help: 'stored in cm',
              control: ParamNumber(params, 'RTL_ALT', unit: 'm', scale: 0.01)),
          ParamRow(
              label: 'Final landing altitude',
              param: 'RTL_ALT_FINAL',
              help: '0 = land',
              control: ParamNumber(params, 'RTL_ALT_FINAL', unit: 'm', scale: 0.01)),
        ]),
      ),
    ]);
  }

  // ── Motor test
  int get _motorCount {
    final c = (params['FRAME_CLASS'] ?? 1).round();
    return const {1: 4, 2: 6, 3: 8, 4: 8, 5: 6, 7: 3}[c] ?? 4;
  }

  Widget _motorTest() {
    final can = link.isConnected && !st.armed && _propsOff;
    final n = _motorCount;
    final ack = _lastAck[209];
    return Column(children: [
      Container(
        margin: const EdgeInsets.only(bottom: 16),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: GcsUi.danger.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: GcsUi.danger.withValues(alpha: 0.6)),
        ),
        child: Row(children: [
          const Icon(Icons.warning_amber_rounded, color: GcsUi.danger, size: 36),
          const SizedBox(width: 14),
          const Expanded(
            child: Text(
                'REMOVE ALL PROPELLERS. Motors spin for real. Battery must be connected for the ESCs.',
                style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
          ),
          Row(children: [
            Checkbox(
                value: _propsOff,
                activeColor: GcsUi.danger,
                onChanged: (v) => setState(() => _propsOff = v ?? false)),
            const Text('Props are off', style: TextStyle(color: Colors.white)),
          ]),
        ]),
      ),
      SetupCard(
        title: 'Spin one motor',
        subtitle: 'Letters go clockwise from front-right. Check each one spins at the matching spot '
            'and in the direction shown. Wrong spot: swap signal wires or set SERVOx_FUNCTION. '
            'Wrong direction: swap two motor wires.',
        icon: Icons.rotate_right,
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(
            width: 260,
            height: 260,
            child: CustomPaint(
                painter: _FramePainter((params['FRAME_CLASS'] ?? 1).round().clamp(1, 7),
                    (params['FRAME_TYPE'] ?? 1).round())),
          ),
          const SizedBox(width: 24),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Throttle ${_motorPct.round()}%', style: const TextStyle(color: Colors.white)),
              Slider(
                  value: _motorPct,
                  min: 3,
                  max: 25,
                  divisions: 22,
                  activeColor: GcsUi.warn,
                  onChanged: (v) => setState(() => _motorPct = v)),
              Text('Duration ${_motorSecs.toStringAsFixed(1)} s', style: const TextStyle(color: Colors.white)),
              Slider(
                  value: _motorSecs,
                  min: 1,
                  max: 5,
                  divisions: 8,
                  activeColor: GcsUi.warn,
                  onChanged: (v) => setState(() => _motorSecs = v)),
              const SizedBox(height: 8),
              Wrap(spacing: 10, runSpacing: 10, children: [
                for (int i = 1; i <= n; i++)
                  ElevatedButton(
                    style: setupButton(GcsUi.warn),
                    onPressed: can ? () => link.motorTest(i, _motorPct, _motorSecs) : null,
                    child: Text('MOTOR ${String.fromCharCode(64 + i)}'),
                  ),
              ]),
              const SizedBox(height: 12),
              Row(children: [
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(foregroundColor: GcsUi.warn),
                  icon: const Icon(Icons.repeat),
                  label: const Text('All in sequence'),
                  onPressed: can ? () => link.motorTest(1, _motorPct, _motorSecs, count: n) : null,
                ),
                const SizedBox(width: 12),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(foregroundColor: GcsUi.danger),
                  icon: const Icon(Icons.stop),
                  label: const Text('Stop'),
                  onPressed: link.isConnected ? () => link.motorTest(1, 0, 0, count: n) : null,
                ),
              ]),
              const SizedBox(height: 10),
              Text(
                  st.armed
                      ? 'Disarm first.'
                      : (!_propsOff
                          ? 'Tick "Props are off" to enable.'
                          : (ack == null ? 'Ready.' : 'FC: motor test ${_ackText[ack] ?? ack}')),
                  style: TextStyle(color: ack != null && ack != 0 ? GcsUi.danger : GcsUi.muted)),
            ]),
          ),
        ]),
      ),
    ]);
  }

  // ── Parameters (full list)
  Widget _parametersPage() {
    final names = params.values.keys
        .where((k) => _filter.isEmpty || k.toLowerCase().contains(_filter.toLowerCase()))
        .toList()
      ..sort();
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 4, 24, 16),
      child: Column(children: [
        TextField(
          style: const TextStyle(color: Colors.white),
          decoration: InputDecoration(
            hintText: 'Search ${params.values.length} parameters (e.g. FRAME, SERIAL4, BATT)…',
            hintStyle: const TextStyle(color: GcsUi.muted),
            prefixIcon: const Icon(Icons.search, color: GcsUi.muted),
            filled: true,
            fillColor: const Color(0xFF111826),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
          ),
          onChanged: (v) => setState(() => _filter = v),
        ),
        const SizedBox(height: 12),
        Expanded(
          child: names.isEmpty
              ? Center(
                  child: Text(params.loading ? 'Loading parameters…' : 'No parameters. Press reload ↻',
                      style: const TextStyle(color: GcsUi.muted)))
              : Container(
                  decoration: BoxDecoration(
                      color: const Color(0xFF111826),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: GcsUi.stroke)),
                  child: ListView.separated(
                    itemCount: names.length,
                    separatorBuilder: (_, __) => const Divider(height: 1, color: GcsUi.stroke),
                    itemBuilder: (_, i) {
                      final k = names[i];
                      return ListTile(
                        dense: true,
                        title: Text(k,
                            style: const TextStyle(
                                color: Colors.white, fontFamily: 'monospace', fontWeight: FontWeight.w600)),
                        trailing: Text(fmtParam(params.values[k]!),
                            style: const TextStyle(color: GcsUi.accent, fontFamily: 'monospace', fontSize: 14)),
                        onTap: () => _editParam(k),
                      );
                    },
                  ),
                ),
        ),
      ]),
    );
  }

  Future<void> _editParam(String name) async {
    final ctl = TextEditingController(text: fmtParam(params[name] ?? 0));
    final v = await showDialog<double>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: const Color(0xFF111826),
        title: Text(name, style: const TextStyle(color: Colors.white, fontFamily: 'monospace')),
        content: TextField(
          controller: ctl,
          autofocus: true,
          style: const TextStyle(color: Colors.white, fontSize: 18),
          keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
          decoration: const InputDecoration(helperText: 'Written to the FC right away',
              helperStyle: TextStyle(color: GcsUi.muted)),
          onSubmitted: (t) => Navigator.pop(c, double.tryParse(t)),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
          ElevatedButton(
              style: setupButton(GcsUi.accent),
              onPressed: () => Navigator.pop(c, double.tryParse(ctl.text)),
              child: const Text('WRITE')),
        ],
      ),
    );
    if (v != null && mounted) await writeParam(context, params, name, v);
  }
}

// ─────────────────────────────── painters ────────────────────────────────────

/// Motor layout, top view, nose up. (angle from nose clockwise, motor number, clockwise?)
class _FramePainter extends CustomPainter {
  final int frameClass, frameType;
  final bool small;
  _FramePainter(this.frameClass, this.frameType, {this.small = false});

  static List<(double, int, bool)> layout(int c, int t) {
    if (c == 1) {
      if (t == 0) return [(90, 1, false), (270, 2, false), (0, 3, true), (180, 4, true)]; // plus
      return [(45, 1, false), (225, 2, false), (315, 3, true), (135, 4, true)]; // X / V / H
    }
    if (c == 2) {
      if (t == 0) {
        return [(0, 1, true), (180, 2, false), (300, 3, true), (120, 4, false), (60, 5, false), (240, 6, true)];
      }
      return [(90, 1, true), (270, 2, false), (330, 3, false), (150, 4, true), (30, 5, true), (210, 6, false)];
    }
    if (c == 3) {
      final l = <(double, int, bool)>[];
      const order = [1, 5, 2, 6, 3, 7, 4, 8]; // rough octa X order around the circle
      for (int i = 0; i < 8; i++) {
        l.add((22.5 + i * 45.0, order[i], i.isEven));
      }
      return l;
    }
    if (c == 7) return [(60, 1, true), (300, 2, false), (180, 4, true)];
    if (c == 5) return [(60, 1, false), (300, 3, true), (180, 5, false)];
    return [(45, 1, false), (225, 2, false), (315, 3, true), (135, 4, true)];
  }

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.shortestSide * (small ? 0.36 : 0.34);
    final motors = layout(frameClass, frameType);
    // test-order letters: clockwise from the nose
    final sorted = [...motors]..sort((a, b) => a.$1.compareTo(b.$1));
    final letter = {for (int i = 0; i < sorted.length; i++) sorted[i].$2: String.fromCharCode(65 + i)};

    final arm = Paint()
      ..color = const Color(0xFF3A475C)
      ..strokeWidth = small ? 4 : 9
      ..strokeCap = StrokeCap.round;
    final positions = <int, Offset>{};
    for (final m in motors) {
      final a = (m.$1 - 90) * math.pi / 180;
      var p = c + Offset(math.cos(a), math.sin(a)) * r;
      if (frameClass == 1 && frameType == 3) p = Offset(p.dx * 1.0, c.dy + (p.dy - c.dy) * 0.75); // H: wider
      if (frameClass == 1 && frameType == 2) p = Offset(c.dx + (p.dx - c.dx) * (p.dy < c.dy ? 1.15 : 0.8), p.dy);
      positions[m.$2] = p;
      canvas.drawLine(c, p, arm);
    }
    // body + nose arrow
    canvas.drawCircle(c, small ? 9 : 22, Paint()..color = const Color(0xFF1F2A3B));
    final nose = Path()
      ..moveTo(c.dx, c.dy - (small ? 15 : 40))
      ..lineTo(c.dx - (small ? 6 : 13), c.dy - (small ? 4 : 14))
      ..lineTo(c.dx + (small ? 6 : 13), c.dy - (small ? 4 : 14))
      ..close();
    canvas.drawPath(nose, Paint()..color = GcsUi.accent);

    final mr = small ? 9.0 : 30.0;
    for (final m in motors) {
      final p = positions[m.$2]!;
      final col = m.$3 ? const Color(0xFFF26B1D) : GcsUi.accent;
      canvas.drawCircle(p, mr, Paint()..color = col.withValues(alpha: 0.18));
      canvas.drawCircle(
          p,
          mr,
          Paint()
            ..color = col
            ..style = PaintingStyle.stroke
            ..strokeWidth = small ? 1.6 : 2.5);
      if (!small) {
        // rotation arrow
        final rect = Rect.fromCircle(center: p, radius: mr + 8);
        final start = -math.pi * 0.85;
        const sweep = math.pi * 1.2;
        final ap = Paint()
          ..color = col
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5;
        canvas.drawArc(rect, m.$3 ? start : start + sweep, m.$3 ? sweep : -sweep, false, ap);
        final endA = m.$3 ? start + sweep : start;
        final tip = p + Offset(math.cos(endA), math.sin(endA)) * (mr + 8);
        final dir = m.$3 ? endA + math.pi / 2 : endA - math.pi / 2;
        final head = Path()
          ..moveTo(tip.dx + math.cos(dir) * 8, tip.dy + math.sin(dir) * 8)
          ..lineTo(tip.dx + math.cos(dir + 2.4) * 8, tip.dy + math.sin(dir + 2.4) * 8)
          ..lineTo(tip.dx + math.cos(dir - 2.4) * 8, tip.dy + math.sin(dir - 2.4) * 8)
          ..close();
        canvas.drawPath(head, Paint()..color = col);
        _text(canvas, '${m.$2}', p + const Offset(0, -6), 20, Colors.white, bold: true);
        _text(canvas, letter[m.$2]!, p + const Offset(0, 13), 13, col, bold: true);
      }
    }
  }

  void _text(Canvas canvas, String s, Offset center, double size, Color color, {bool bold = false}) {
    final tp = TextPainter(
      text: TextSpan(
          text: s,
          style: TextStyle(color: color, fontSize: size, fontWeight: bold ? FontWeight.w800 : FontWeight.w500)),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, center - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  bool shouldRepaint(covariant _FramePainter old) =>
      old.frameClass != frameClass || old.frameType != frameType;
}

/// Simple side/top sketch of the pose the accel calibration wants.
class _PosePainter extends CustomPainter {
  final int pos;
  _PosePainter(this.pos);

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    // ground line
    canvas.drawLine(Offset(8, size.height - 10), Offset(size.width - 8, size.height - 10),
        Paint()
          ..color = GcsUi.muted
          ..strokeWidth = 2);
    canvas.save();
    canvas.translate(c.dx, c.dy);
    // angle of the drone body drawn from the side (nose to the right)
    final angle = {1: 0.0, 2: 0.0, 3: 0.0, 4: math.pi / 2, 5: -math.pi / 2, 6: math.pi}[pos] ?? 0.0;
    canvas.rotate(angle);
    final body = Paint()..color = const Color(0xFF3A475C);
    if (pos == 2 || pos == 3) {
      // seen from behind, rolled 90°
      canvas.rotate(pos == 2 ? -math.pi / 2 : math.pi / 2);
    }
    canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromCenter(center: Offset.zero, width: 80, height: 14),
        const Radius.circular(5)), body);
    final prop = Paint()
      ..color = GcsUi.accent
      ..strokeWidth = 3;
    canvas.drawLine(const Offset(-44, -12), const Offset(-24, -12), prop);
    canvas.drawLine(const Offset(24, -12), const Offset(44, -12), prop);
    if (!(pos == 2 || pos == 3)) {
      // nose marker
      canvas.drawCircle(const Offset(40, 0), 5, Paint()..color = const Color(0xFFF26B1D));
    }
    canvas.restore();
    final label = {1: 'level', 2: 'left down', 3: 'right down', 4: 'nose down', 5: 'nose up', 6: 'on its back'}[pos]!;
    final tp = TextPainter(
        text: TextSpan(text: label, style: const TextStyle(color: GcsUi.muted, fontSize: 11)),
        textDirection: TextDirection.ltr)
      ..layout();
    tp.paint(canvas, Offset(c.dx - tp.width / 2, 0));
  }

  @override
  bool shouldRepaint(covariant _PosePainter old) => old.pos != pos;
}

class _Legend extends StatelessWidget {
  final Color color;
  final String text;
  const _Legend(this.color, this.text);
  @override
  Widget build(BuildContext context) => Row(mainAxisSize: MainAxisSize.min, children: [
        Container(width: 14, height: 8, decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(2))),
        const SizedBox(width: 6),
        Text(text, style: const TextStyle(color: GcsUi.muted, fontSize: 11.5)),
      ]);
}

/// One RC channel: 800–2200 µs scale, saved min/max range, live capture, trim and value.
class _RcBarPainter extends CustomPainter {
  final int? value, capMin, capMax;
  final double? min, max, trim;
  _RcBarPainter({this.value, this.min, this.max, this.trim, this.capMin, this.capMax});

  @override
  void paint(Canvas canvas, Size size) {
    double x(num us) => ((us - 800) / 1400).clamp(0.0, 1.0) * size.width;
    final h = size.height;
    final r = Radius.circular(h / 2);
    canvas.drawRRect(RRect.fromRectAndRadius(Offset.zero & size, r), Paint()..color = const Color(0xFF0B1220));
    if (min != null && max != null) {
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTRB(x(min!), 0, x(max!), h), r),
          Paint()..color = const Color(0x552BD4FF));
    }
    if (capMin != null && capMax != null) {
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTRB(x(capMin!), 3, x(capMax!), h - 3), r),
          Paint()..color = const Color(0x99FFB020));
    }
    // 1500 centre line
    canvas.drawLine(Offset(x(1500), 0), Offset(x(1500), h), Paint()..color = const Color(0x33FFFFFF));
    if (trim != null) {
      canvas.drawLine(Offset(x(trim!), 1), Offset(x(trim!), h - 1),
          Paint()
            ..color = Colors.white
            ..strokeWidth = 2);
    }
    if (value != null) {
      final vx = x(value!);
      canvas.drawCircle(Offset(vx, h / 2), h / 2 - 2, Paint()..color = GcsUi.accent);
      canvas.drawCircle(
          Offset(vx, h / 2),
          h / 2 - 2,
          Paint()
            ..color = Colors.black
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.5);
    }
  }

  @override
  bool shouldRepaint(covariant _RcBarPainter o) =>
      o.value != value || o.min != min || o.max != max || o.trim != trim || o.capMin != capMin || o.capMax != capMax;
}
