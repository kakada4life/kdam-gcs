import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';

/// Shared colors for the flight and mission screens.
class GcsUi {
  static const bg = Color(0xFF0A0F17);
  static const panel = Color(0xD90E141E);
  static const stroke = Color(0x22FFFFFF);
  static const accent = Color(0xFF2BD4FF);
  static const ok = Color(0xFF2EE59D);
  static const warn = Color(0xFFFFB020);
  static const danger = Color(0xFFFF4D4F);
  static const muted = Color(0xFF8A96A8);

  static const satelliteTiles =
      'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}';
  static const streetTiles = 'https://tile.openstreetmap.org/{z}/{x}/{y}.png';

  /// Map data credit required by the tile providers' terms
  /// (OpenStreetMap: ODbL; Esri World Imagery: Esri attribution).
  static Widget mapAttribution({required bool satellite}) => SimpleAttributionWidget(
        alignment: Alignment.bottomRight,
        backgroundColor: const Color(0x99000000),
        source: Text(
          satellite
              ? 'Powered by Esri | Esri, Maxar, Earthstar Geographics, GIS User Community'
              : '© OpenStreetMap contributors',
          style: const TextStyle(color: Colors.white70, fontSize: 10),
        ),
      );

  static BoxDecoration panelBox({double radius = 14}) => BoxDecoration(
        color: panel,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: stroke),
      );
}

/// Round translucent icon button used on top of the map.
class GcsRoundButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback? onTap;
  final Color color;
  final String? tooltip;

  const GcsRoundButton(this.icon, this.onTap,
      {super.key, this.color = Colors.white, this.tooltip});

  @override
  Widget build(BuildContext context) {
    final btn = Material(
      color: GcsUi.panel,
      shape: const CircleBorder(side: BorderSide(color: GcsUi.stroke)),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Icon(icon, color: onTap == null ? GcsUi.muted : color, size: 22),
        ),
      ),
    );
    return tooltip == null ? btn : Tooltip(message: tooltip!, child: btn);
  }
}

/// Drone arrow drawn on the map (point it with Transform.rotate).
class DroneMarker extends StatelessWidget {
  const DroneMarker({super.key});

  @override
  Widget build(BuildContext context) => CustomPaint(painter: _DroneMarkerPainter());
}

class _DroneMarkerPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.width / 2;
    canvas.drawCircle(c, r * 0.95, Paint()..color = const Color(0x332BD4FF));
    final arrow = Path()
      ..moveTo(c.dx, c.dy - r * 0.75)
      ..lineTo(c.dx + r * 0.5, c.dy + r * 0.55)
      ..lineTo(c.dx, c.dy + r * 0.28)
      ..lineTo(c.dx - r * 0.5, c.dy + r * 0.55)
      ..close();
    canvas.drawPath(
        arrow,
        Paint()
          ..color = Colors.black54
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3));
    canvas.drawPath(arrow, Paint()..color = GcsUi.accent);
    canvas.drawPath(
        arrow,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Green "H" home marker.
class HomeMarker extends StatelessWidget {
  const HomeMarker({super.key});

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          color: GcsUi.ok,
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 2),
        ),
        alignment: Alignment.center,
        child: const Text('H',
            style: TextStyle(color: Colors.black, fontWeight: FontWeight.w900)),
      );
}
