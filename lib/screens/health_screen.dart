import 'package:flutter/material.dart';

import '../models/drone_state.dart';
import '../widgets/flight/gcs_ui.dart';
import '../widgets/setup/setup_widgets.dart';

/// Live vibration, accelerometer clipping and EKF health.
/// Vibration: ArduPilot's guide says < 15 m/s/s is good, > 30 causes
/// altitude / position problems, and clipping should stay at 0.
class HealthScreen extends StatelessWidget {
  final DroneState state;
  const HealthScreen({super.key, required this.state});

  static const _xc = Color(0xFF2BD4FF), _yc = Color(0xFFFFB020), _zc = Color(0xFFFF5FA2);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: GcsUi.bg,
      appBar: AppBar(
        backgroundColor: GcsUi.bg,
        foregroundColor: Colors.white,
        title: const Text('Vibration & health', style: TextStyle(fontWeight: FontWeight.w800)),
      ),
      body: ListenableBuilder(
        listenable: state,
        builder: (context, _) => SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: Column(children: [
                _vibration(),
                _clipping(),
                _ekf(),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  // ── vibration ─────────────────────────────────────────────
  Widget _vibration() {
    final s = state;
    final lvl = s.vibeLevel;
    final pill = !s.hasVibe
        ? const StatusPill('No data', GcsUi.muted)
        : StatusPill(['Good', 'Watch it', 'Too high'][lvl], [GcsUi.ok, GcsUi.warn, GcsUi.danger][lvl],
            icon: [Icons.check, Icons.warning_amber, Icons.error_outline][lvl]);
    return SetupCard(
      title: 'Vibration',
      subtitle: 'Below 15 is good, 15-30 is OK, above 30 hurts altitude and position hold. '
          'Check it in a hover: on the ground the motors are not loaded.',
      icon: Icons.vibration,
      trailing: pill,
      child: Column(children: [
        _vibeBar('X', s.vibeX, _xc),
        _vibeBar('Y', s.vibeY, _yc),
        _vibeBar('Z', s.vibeZ, _zc),
        const SizedBox(height: 14),
        SizedBox(
          height: 170,
          width: double.infinity,
          child: CustomPaint(painter: _VibeChart(List.of(s.vibeHistory))),
        ),
        const SizedBox(height: 6),
        const Row(children: [
          _Key(_xc, 'X'),
          SizedBox(width: 14),
          _Key(_yc, 'Y'),
          SizedBox(width: 14),
          _Key(_zc, 'Z'),
          Spacer(),
          Text('last ~4 minutes · dashed lines at 15 and 30',
              style: TextStyle(color: GcsUi.muted, fontSize: 11.5)),
        ]),
      ]),
    );
  }

  Widget _vibeBar(String axis, double v, Color c) {
    final col = v > 30 ? GcsUi.danger : (v > 15 ? GcsUi.warn : c);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(children: [
        SizedBox(
            width: 26,
            child: Text(axis, style: TextStyle(color: c, fontWeight: FontWeight.w800, fontSize: 15))),
        Expanded(
          child: SizedBox(
            height: 16,
            child: CustomPaint(painter: _BarPainter(v / 60, col, const [15 / 60, 30 / 60])),
          ),
        ),
        SizedBox(
          width: 110,
          child: Text('${v.toStringAsFixed(1)} m/s²',
              textAlign: TextAlign.right,
              style: const TextStyle(color: Colors.white, fontFamily: 'monospace', fontSize: 13)),
        ),
      ]),
    );
  }

  // ── clipping ──────────────────────────────────────────────
  Widget _clipping() {
    final s = state;
    final rising = s.clippingRecently;
    return SetupCard(
      title: 'Accelerometer clipping',
      subtitle: 'How many times each IMU hit its limit since boot. It should stay at 0; '
          'if it climbs in flight, soft-mount the FC or balance the props.',
      icon: Icons.content_cut,
      trailing: !s.hasVibe
          ? const StatusPill('No data', GcsUi.muted)
          : rising
              ? const StatusPill('Rising now!', GcsUi.danger, icon: Icons.error_outline)
              : StatusPill(s.clipping.every((c) => c == 0) ? 'None' : 'Not rising', GcsUi.ok,
                  icon: Icons.check),
      child: Row(children: [
        for (int i = 0; i < 3; i++)
          Expanded(
            child: Container(
              margin: EdgeInsets.only(right: i < 2 ? 12 : 0),
              padding: const EdgeInsets.symmetric(vertical: 14),
              decoration: BoxDecoration(
                color: const Color(0xFF0B1220),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: s.clipping[i] > 0 ? GcsUi.warn.withValues(alpha: 0.5) : GcsUi.stroke),
              ),
              child: Column(children: [
                Text('${s.clipping[i]}',
                    style: TextStyle(
                        color: s.clipping[i] > 0 ? GcsUi.warn : Colors.white,
                        fontSize: 26,
                        fontWeight: FontWeight.w800)),
                Text('IMU ${i + 1}', style: const TextStyle(color: GcsUi.muted, fontSize: 12)),
              ]),
            ),
          ),
      ]),
    );
  }

  // ── EKF ───────────────────────────────────────────────────
  static const _flagNames = {
    1: 'Attitude',
    2: 'Horizontal velocity',
    4: 'Vertical velocity',
    8: 'Horizontal position (relative)',
    16: 'Horizontal position (GPS)',
    32: 'Vertical position',
  };

  Widget _ekf() {
    final s = state;
    final worst = [s.ekfVel, s.ekfPosH, s.ekfPosV, s.ekfCompass].reduce((a, b) => a > b ? a : b);
    final bad = (s.ekfFlags & 1) == 0 || (s.ekfFlags & 1024) != 0 || worst > 0.8;
    final warn = worst > 0.5 || (s.ekfFlags & 32768) != 0;
    return SetupCard(
      title: 'EKF (position estimator)',
      subtitle: 'How much the FC trusts its own estimates. Bars should stay short (below 0.5). '
          'Compass is off on this drone, so that bar stays at 0.',
      icon: Icons.insights,
      trailing: !s.hasEkf
          ? const StatusPill('No data', GcsUi.muted)
          : bad
              ? const StatusPill('Not ready', GcsUi.danger, icon: Icons.error_outline)
              : warn
                  ? const StatusPill('Check', GcsUi.warn, icon: Icons.warning_amber)
                  : const StatusPill('Healthy', GcsUi.ok, icon: Icons.check),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        for (final e in [
          ('Velocity', s.ekfVel),
          ('Position (horizontal)', s.ekfPosH),
          ('Position (vertical)', s.ekfPosV),
          ('Compass', s.ekfCompass),
        ])
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: Row(children: [
              SizedBox(
                  width: 170,
                  child: Text(e.$1, style: const TextStyle(color: Colors.white, fontSize: 13))),
              Expanded(
                child: SizedBox(
                  height: 12,
                  child: CustomPaint(
                    painter: _BarPainter(
                        e.$2, e.$2 > 0.8 ? GcsUi.danger : (e.$2 > 0.5 ? GcsUi.warn : GcsUi.ok), const [0.5, 0.8]),
                  ),
                ),
              ),
              SizedBox(
                width: 60,
                child: Text(e.$2.toStringAsFixed(2),
                    textAlign: TextAlign.right,
                    style: const TextStyle(color: Colors.white, fontFamily: 'monospace', fontSize: 13)),
              ),
            ]),
          ),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final f in _flagNames.entries)
            StatusPill(f.value, (s.ekfFlags & f.key) != 0 ? GcsUi.ok : GcsUi.muted,
                icon: (s.ekfFlags & f.key) != 0 ? Icons.check : Icons.remove),
          if ((s.ekfFlags & 1024) != 0) const StatusPill('Not initialised', GcsUi.danger),
          if ((s.ekfFlags & 32768) != 0) const StatusPill('GPS glitch', GcsUi.danger),
        ]),
        const SizedBox(height: 8),
        const Text('Without GPS (indoors) only Attitude and the vertical items turn green. That is normal.',
            style: TextStyle(color: GcsUi.muted, fontSize: 12)),
      ]),
    );
  }
}

class _Key extends StatelessWidget {
  final Color c;
  final String t;
  const _Key(this.c, this.t);
  @override
  Widget build(BuildContext context) => Row(mainAxisSize: MainAxisSize.min, children: [
        Container(width: 14, height: 3, color: c),
        const SizedBox(width: 5),
        Text(t, style: const TextStyle(color: GcsUi.muted, fontSize: 12)),
      ]);
}

/// Horizontal bar: fraction 0..1 filled, with tick marks at [marks].
class _BarPainter extends CustomPainter {
  final double frac;
  final Color color;
  final List<double> marks;
  _BarPainter(this.frac, this.color, this.marks);

  @override
  void paint(Canvas canvas, Size size) {
    final r = Radius.circular(size.height / 2);
    canvas.drawRRect(RRect.fromRectAndRadius(Offset.zero & size, r), Paint()..color = const Color(0xFF0B1220));
    final w = size.width * frac.clamp(0.0, 1.0);
    if (w > 0) {
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(0, 0, w, size.height), r), Paint()..color = color);
    }
    for (final m in marks) {
      canvas.drawLine(Offset(size.width * m, 0), Offset(size.width * m, size.height),
          Paint()
            ..color = Colors.white38
            ..strokeWidth = 1.5);
    }
  }

  @override
  bool shouldRepaint(covariant _BarPainter o) => o.frac != frac || o.color != color;
}

/// Rolling line chart of vibration X/Y/Z (0-60 m/s/s).
class _VibeChart extends CustomPainter {
  final List<List<double>> h;
  _VibeChart(this.h);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRRect(RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(10)),
        Paint()..color = const Color(0xFF0B1220));
    double y(double v) => size.height - (v / 60).clamp(0.0, 1.0) * (size.height - 8) - 4;
    for (final t in [15.0, 30.0, 45.0]) {
      final p = Paint()
        ..color = t == 45 ? Colors.white10 : Colors.white24
        ..strokeWidth = 1;
      for (double x = 0; x < size.width; x += 8) {
        canvas.drawLine(Offset(x, y(t)), Offset(x + 4, y(t)), p);
      }
      final tp = TextPainter(
          text: TextSpan(text: t.toInt().toString(), style: const TextStyle(color: Colors.white38, fontSize: 10)),
          textDirection: TextDirection.ltr)
        ..layout();
      tp.paint(canvas, Offset(4, y(t) - 12));
    }
    if (h.length < 2) return;
    const n = 480; // matches DroneState.vibeHistory length
    final dx = size.width / (n - 1);
    final x0 = size.width - (h.length - 1) * dx;
    const colors = [HealthScreen._xc, HealthScreen._yc, HealthScreen._zc];
    for (int a = 0; a < 3; a++) {
      final path = Path();
      for (int i = 0; i < h.length; i++) {
        final pt = Offset(x0 + i * dx, y(h[i][a]));
        i == 0 ? path.moveTo(pt.dx, pt.dy) : path.lineTo(pt.dx, pt.dy);
      }
      canvas.drawPath(
          path,
          Paint()
            ..color = colors[a]
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.8);
    }
  }

  @override
  bool shouldRepaint(covariant _VibeChart o) => true;
}
