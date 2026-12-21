import 'dart:math' as math;
import 'package:flutter/material.dart';

/// Round artificial horizon with a compass ring, in the style of
/// commercial GCS apps.
///   - inner disc: sky/ground, pitch ladder, roll scale + pointer, aircraft
///   - outer ring: compass rose that turns with heading, fixed index on top
class AttitudeIndicator extends StatelessWidget {
  final double roll; // degrees, right wing down = positive
  final double pitch; // degrees, nose up = positive
  final double heading; // degrees 0-360
  final double size;

  const AttitudeIndicator({
    super.key,
    required this.roll,
    required this.pitch,
    required this.heading,
    this.size = 220,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _AttitudePainter(roll: roll, pitch: pitch, heading: heading),
        ),
      ),
    );
  }
}

class _AttitudePainter extends CustomPainter {
  final double roll, pitch, heading;
  _AttitudePainter(
      {required this.roll, required this.pitch, required this.heading});

  static const _sky1 = Color(0xFF1F6FD1);
  static const _sky2 = Color(0xFF7FBDF5);
  static const _gnd1 = Color(0xFF8A5A2B);
  static const _gnd2 = Color(0xFF4B2E14);
  static const _accent = Color(0xFFFFC107);

  double _rad(double d) => d * math.pi / 180;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final outerR = size.width / 2;
    final ringW = outerR * 0.17; // compass ring width
    final r = outerR - ringW; // horizon disc radius
    final pxPerDeg = r / 32; // ±32° of pitch fills the disc

    _paintCompassRing(canvas, c, outerR, ringW);

    // ── horizon disc (clipped) ──
    canvas.save();
    canvas.clipPath(Path()..addOval(Rect.fromCircle(center: c, radius: r)));
    canvas.translate(c.dx, c.dy);
    canvas.rotate(-_rad(roll));
    final pitchPx = pitch.clamp(-90.0, 90.0) * pxPerDeg;
    canvas.translate(0, pitchPx);

    final big = r * 4;
    canvas.drawRect(
      Rect.fromLTRB(-big, -big, big, 0),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [_sky1, _sky2],
        ).createShader(Rect.fromLTRB(-r, -r * 1.2, r, 0)),
    );
    canvas.drawRect(
      Rect.fromLTRB(-big, 0, big, big),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [_gnd1, _gnd2],
        ).createShader(Rect.fromLTRB(-r, 0, r, r * 1.2)),
    );
    canvas.drawLine(Offset(-big, 0), Offset(big, 0),
        Paint()
          ..color = Colors.white
          ..strokeWidth = 2);

    // pitch ladder
    final ladder = Paint()
      ..color = Colors.white.withValues(alpha: 0.9)
      ..strokeWidth = 1.4;
    for (int deg = -60; deg <= 60; deg += 5) {
      if (deg == 0) continue;
      final y = -deg * pxPerDeg;
      if ((y + pitchPx).abs() > r * 0.85) continue; // only near the view
      final major = deg % 10 == 0;
      final half = major ? r * 0.28 : r * 0.13;
      canvas.drawLine(Offset(-half, y), Offset(half, y), ladder);
      if (major) {
        _text(canvas, '${deg.abs()}', Offset(-half - r * 0.12, y),
            r * 0.085, Colors.white);
        _text(canvas, '${deg.abs()}', Offset(half + r * 0.12, y), r * 0.085,
            Colors.white);
      }
    }
    canvas.restore();

    // ── roll scale (fixed) ──
    final scale = Paint()
      ..color = Colors.white
      ..strokeWidth = 1.6
      ..style = PaintingStyle.stroke;
    final arcR = r * 0.86;
    canvas.drawArc(Rect.fromCircle(center: c, radius: arcR), _rad(-150),
        _rad(120), false, scale);
    for (final a in [-60, -45, -30, -20, -10, 0, 10, 20, 30, 45, 60]) {
      final len = (a % 30 == 0) ? r * 0.1 : r * 0.06;
      final ang = _rad(a - 90.0);
      final p1 = c + Offset(math.cos(ang), math.sin(ang)) * arcR;
      final p2 = c + Offset(math.cos(ang), math.sin(ang)) * (arcR - len);
      canvas.drawLine(p1, p2, scale);
    }
    // fixed zero mark
    final zero = Path()
      ..moveTo(c.dx, c.dy - arcR)
      ..lineTo(c.dx - r * 0.05, c.dy - arcR - r * 0.08)
      ..lineTo(c.dx + r * 0.05, c.dy - arcR - r * 0.08)
      ..close();
    canvas.drawPath(zero, Paint()..color = Colors.white);
    // roll pointer (turns with roll)
    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(-_rad(roll));
    final ptr = Path()
      ..moveTo(0, -arcR + 2)
      ..lineTo(-r * 0.06, -arcR + r * 0.11)
      ..lineTo(r * 0.06, -arcR + r * 0.11)
      ..close();
    canvas.drawPath(ptr, Paint()..color = _accent);
    canvas.restore();

    // ── aircraft symbol (fixed) ──
    final plane = Paint()
      ..color = _accent
      ..strokeWidth = r * 0.045
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    final shadow = Paint()
      ..color = Colors.black54
      ..strokeWidth = r * 0.075
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    final wing = Path()
      ..moveTo(c.dx - r * 0.55, c.dy)
      ..lineTo(c.dx - r * 0.2, c.dy)
      ..lineTo(c.dx - r * 0.1, c.dy + r * 0.09)
      ..moveTo(c.dx + r * 0.55, c.dy)
      ..lineTo(c.dx + r * 0.2, c.dy)
      ..lineTo(c.dx + r * 0.1, c.dy + r * 0.09);
    canvas.drawPath(wing, shadow);
    canvas.drawPath(wing, plane);
    canvas.drawCircle(c, r * 0.035, Paint()..color = _accent);

    // ── readouts ──
    _pill(canvas, Offset(c.dx, c.dy - r * 0.5),
        '${(heading.round() % 360).toString().padLeft(3, '0')}°', r * 0.1,
        bg: const Color(0xCC000000), fg: _accent);
    _pill(canvas, Offset(c.dx, c.dy + r * 0.62),
        'R ${roll.toStringAsFixed(0)}°   P ${pitch.toStringAsFixed(0)}°',
        r * 0.085);

    // disc border
    canvas.drawCircle(
        c,
        r,
        Paint()
          ..color = Colors.white24
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5);
  }

  void _paintCompassRing(Canvas canvas, Offset c, double outerR, double w) {
    final midR = outerR - w / 2;
    canvas.drawCircle(
        c,
        midR,
        Paint()
          ..color = const Color(0xE6101722)
          ..style = PaintingStyle.stroke
          ..strokeWidth = w);
    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(-_rad(heading));
    final tick = Paint()..color = Colors.white70;
    for (int d = 0; d < 360; d += 10) {
      final ang = _rad(d - 90.0);
      final dir = Offset(math.cos(ang), math.sin(ang));
      final major = d % 30 == 0;
      tick.strokeWidth = major ? 1.6 : 1;
      canvas.drawLine(dir * (outerR - 2), dir * (outerR - (major ? w * 0.32 : w * 0.2)), tick);
      if (d % 90 == 0) {
        final label = const {0: 'N', 90: 'E', 180: 'S', 270: 'W'}[d]!;
        canvas.save();
        canvas.translate(dir.dx * (midR - w * 0.05), dir.dy * (midR - w * 0.05));
        canvas.rotate(_rad(d.toDouble()));
        _text(canvas, label, Offset.zero, w * 0.48,
            d == 0 ? const Color(0xFFFF5252) : Colors.white,
            bold: true);
        canvas.restore();
      }
    }
    canvas.restore();
    // fixed index at the top (small, so the N/E/S/W letters stay visible)
    final idx = Path()
      ..moveTo(c.dx, c.dy - outerR + w * 0.3)
      ..lineTo(c.dx - w * 0.22, c.dy - outerR)
      ..lineTo(c.dx + w * 0.22, c.dy - outerR)
      ..close();
    canvas.drawPath(idx, Paint()..color = _accent);
  }

  void _text(Canvas canvas, String s, Offset center, double fontSize, Color color,
      {bool bold = false}) {
    final tp = TextPainter(
      text: TextSpan(
        text: s,
        style: TextStyle(
            color: color,
            fontSize: fontSize,
            fontWeight: bold ? FontWeight.w800 : FontWeight.w600,
            shadows: const [Shadow(blurRadius: 2, color: Colors.black54)]),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, center - Offset(tp.width / 2, tp.height / 2));
  }

  void _pill(Canvas canvas, Offset center, String s, double fontSize,
      {Color bg = const Color(0xAA000000), Color fg = Colors.white}) {
    final tp = TextPainter(
      text: TextSpan(
          text: s,
          style: TextStyle(
              color: fg,
              fontSize: fontSize,
              fontWeight: FontWeight.w700,
              fontFeatures: const [FontFeature.tabularFigures()])),
      textDirection: TextDirection.ltr,
    )..layout();
    final rect = Rect.fromCenter(
        center: center, width: tp.width + fontSize * 1.2, height: tp.height + fontSize * 0.5);
    canvas.drawRRect(RRect.fromRectAndRadius(rect, Radius.circular(fontSize)),
        Paint()..color = bg);
    tp.paint(canvas, center - Offset(tp.width / 2, tp.height / 2));
  }

  @override
  bool shouldRepaint(_AttitudePainter old) =>
      old.roll != roll || old.pitch != pitch || old.heading != heading;
}
