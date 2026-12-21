import 'package:flutter/material.dart';

/// Drag the knob all the way right to confirm (like DJI/QGC arm sliders).
class SlideToConfirm extends StatefulWidget {
  final String label;
  final Color color;
  final IconData icon;
  final VoidCallback onConfirmed;

  const SlideToConfirm({
    super.key,
    required this.label,
    required this.color,
    required this.icon,
    required this.onConfirmed,
  });

  @override
  State<SlideToConfirm> createState() => _SlideToConfirmState();
}

class _SlideToConfirmState extends State<SlideToConfirm> {
  double _pos = 0; // 0..1
  bool _done = false;

  @override
  Widget build(BuildContext context) {
    const h = 58.0;
    return LayoutBuilder(builder: (context, c) {
      final travel = c.maxWidth - h;
      return Container(
        height: h,
        decoration: BoxDecoration(
          color: widget.color.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(h / 2),
          border: Border.all(color: widget.color.withValues(alpha: 0.6)),
        ),
        child: Stack(
          alignment: Alignment.centerLeft,
          children: [
            Positioned.fill(
              child: Center(
                child: Opacity(
                  opacity: (1 - _pos * 1.4).clamp(0.0, 1.0),
                  child: Text(
                    widget.label,
                    style: TextStyle(
                      color: widget.color,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1.2,
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              left: _pos * travel,
              child: GestureDetector(
                onHorizontalDragUpdate: (d) {
                  if (_done) return;
                  setState(() =>
                      _pos = (_pos + d.delta.dx / travel).clamp(0.0, 1.0));
                },
                onHorizontalDragEnd: (_) {
                  if (_done) return;
                  if (_pos > 0.9) {
                    setState(() {
                      _pos = 1;
                      _done = true;
                    });
                    widget.onConfirmed();
                  } else {
                    setState(() => _pos = 0);
                  }
                },
                child: Container(
                  width: h,
                  height: h,
                  decoration: BoxDecoration(
                    color: widget.color,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                          color: widget.color.withValues(alpha: 0.5),
                          blurRadius: 12)
                    ],
                  ),
                  child: Icon(widget.icon, color: Colors.black),
                ),
              ),
            ),
          ],
        ),
      );
    });
  }
}
