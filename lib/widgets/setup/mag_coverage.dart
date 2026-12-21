import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../flight/gcs_ui.dart';

/// Coverage map for the onboard compass calibration.
///
/// ArduPilot splits the sphere of field directions into 80 sections
/// (AP_GeodesicGrid: 20 icosahedron faces x 4) and reports which ones it has
/// samples for in MAG_CAL_PROGRESS.completion_mask. Each section is drawn as a
/// dot at its centre on two discs: the +Z half and the -Z half of the sphere.
/// Grey dots are orientations the drone has not been turned through yet.
class MagCoverage extends StatelessWidget {
  final List<int>? mask; // 10 bytes, null = nothing yet
  final double size;
  const MagCoverage({super.key, required this.mask, this.size = 120});

  static bool covered(List<int>? mask, int i) => mask != null && (mask[i >> 3] & (1 << (i & 7))) != 0;

  static int count(List<int>? mask) {
    if (mask == null) return 0;
    int n = 0;
    for (int i = 0; i < 80; i++) {
      if (covered(mask, i)) n++;
    }
    return n;
  }

  @override
  Widget build(BuildContext context) {
    Widget half(bool top, String label) => Column(mainAxisSize: MainAxisSize.min, children: [
          CustomPaint(size: Size.square(size), painter: _HalfPainter(mask, top)),
          const SizedBox(height: 4),
          Text(label, style: const TextStyle(color: GcsUi.muted, fontSize: 11)),
        ]);
    return Wrap(spacing: 16, runSpacing: 8, children: [half(true, 'Side A'), half(false, 'Side B')]);
  }
}

class _HalfPainter extends CustomPainter {
  final List<int>? mask;
  final bool top;
  _HalfPainter(this.mask, this.top);

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.width / 2 - 6;
    canvas.drawCircle(c, r + 4, Paint()..color = const Color(0x22FFFFFF));
    canvas.drawCircle(
        c,
        r + 4,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = GcsUi.stroke);
    final on = Paint()..color = GcsUi.ok;
    final off = Paint()..color = const Color(0xFF4A5260);
    for (int i = 0; i < 80; i++) {
      final v = _sections[i];
      final z = v[2];
      // equator sections (z = 0) belong to both halves
      if (top ? z < -0.01 : z > 0.01) continue;
      // azimuthal equal-area projection of the half sphere onto a disc
      final k = math.sqrt(2 / (1 + z.abs())) / math.sqrt2;
      final p = c + Offset(v[0] * k * r, (top ? -v[1] : v[1]) * k * r);
      canvas.drawCircle(p, size.width / 17, MagCoverage.covered(mask, i) ? on : off);
    }
  }

  @override
  bool shouldRepaint(_HalfPainter old) => old.mask != mask || old.top != top;
}

/// Unit-vector centre of each section, generated from ArduPilot's
/// AP_GeodesicGrid::section() (index = 4 * triangle + subtriangle).
const List<List<double>> _sections = [
  [-0.934, 0.000, -0.356], [-0.939, 0.294, -0.177], [-0.758, 0.000, -0.652], [-0.939, -0.294, -0.177],
  [-0.578, -0.577, -0.577], [-0.581, -0.286, -0.762], [-0.762, -0.581, -0.287], [-0.287, -0.762, -0.581],
  [-0.357, -0.934, -0.000], [-0.653, -0.758, 0.000], [-0.175, -0.940, -0.294], [-0.175, -0.940, 0.294],
  [0.000, -0.357, -0.934], [-0.294, -0.176, -0.939], [-0.000, -0.653, -0.757], [0.294, -0.176, -0.939],
  [0.357, -0.934, -0.000], [0.180, -0.939, -0.294], [0.180, -0.939, 0.294], [0.653, -0.758, 0.000],
  [0.578, -0.577, -0.577], [0.287, -0.762, -0.581], [0.581, -0.286, -0.762], [0.762, -0.581, -0.287],
  [0.934, 0.000, -0.356], [0.939, -0.294, -0.177], [0.758, 0.000, -0.652], [0.939, 0.294, -0.177],
  [0.578, 0.577, -0.577], [0.581, 0.286, -0.762], [0.762, 0.581, -0.287], [0.287, 0.762, -0.581],
  [-0.000, 0.357, -0.934], [0.294, 0.178, -0.939], [-0.000, 0.653, -0.757], [-0.294, 0.178, -0.939],
  [-0.578, 0.577, -0.577], [-0.287, 0.762, -0.581], [-0.762, 0.581, -0.287], [-0.581, 0.286, -0.762],
  [0.934, 0.000, 0.356], [0.939, -0.294, 0.177], [0.758, 0.000, 0.652], [0.939, 0.294, 0.177],
  [0.578, 0.577, 0.577], [0.581, 0.286, 0.762], [0.762, 0.581, 0.287], [0.287, 0.762, 0.581],
  [0.357, 0.934, -0.000], [0.653, 0.758, 0.000], [0.175, 0.940, 0.294], [0.175, 0.940, -0.294],
  [-0.000, 0.357, 0.934], [0.294, 0.176, 0.939], [-0.000, 0.653, 0.757], [-0.294, 0.176, 0.939],
  [-0.357, 0.934, -0.000], [-0.180, 0.939, 0.294], [-0.180, 0.939, -0.294], [-0.653, 0.758, 0.000],
  [-0.578, 0.577, 0.577], [-0.287, 0.762, 0.581], [-0.581, 0.286, 0.762], [-0.762, 0.581, 0.287],
  [-0.934, 0.000, 0.356], [-0.939, 0.294, 0.177], [-0.758, 0.000, 0.652], [-0.939, -0.294, 0.177],
  [-0.578, -0.577, 0.577], [-0.581, -0.286, 0.762], [-0.762, -0.581, 0.287], [-0.287, -0.762, 0.581],
  [0.000, -0.357, 0.934], [-0.294, -0.178, 0.939], [0.000, -0.653, 0.757], [0.294, -0.178, 0.939],
  [0.578, -0.577, 0.577], [0.287, -0.762, 0.581], [0.762, -0.581, 0.287], [0.581, -0.286, 0.762],
];
