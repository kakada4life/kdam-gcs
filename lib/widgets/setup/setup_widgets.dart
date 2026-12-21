import 'package:flutter/material.dart';
import '../../models/param_store.dart';
import '../flight/gcs_ui.dart';

/// Shared building blocks for the vehicle Setup screen.

class SetupCard extends StatelessWidget {
  final String title;
  final String? subtitle;
  final IconData? icon;
  final Widget child;
  final Widget? trailing;
  const SetupCard(
      {super.key,
      required this.title,
      this.subtitle,
      this.icon,
      required this.child,
      this.trailing});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: const Color(0xFF111826),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: GcsUi.stroke),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          if (icon != null) ...[
            Icon(icon, color: GcsUi.accent, size: 20),
            const SizedBox(width: 10),
          ],
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title,
                  style: const TextStyle(
                      color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700)),
              if (subtitle != null)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Text(subtitle!,
                      style: const TextStyle(color: GcsUi.muted, fontSize: 12.5)),
                ),
            ]),
          ),
          if (trailing != null) trailing!,
        ]),
        const SizedBox(height: 14),
        child,
      ]),
    );
  }
}

/// Shows "loading parameters" instead of a control when the value isn't known yet.
class ParamMissing extends StatelessWidget {
  final String name;
  final ParamStore params;
  const ParamMissing(this.name, this.params, {super.key});
  @override
  Widget build(BuildContext context) => Text(
        params.loading
            ? 'loading…'
            : (params.total == 0 ? 'load parameters first' : '$name not on this FC'),
        style: const TextStyle(color: GcsUi.muted, fontSize: 12.5),
      );
}

/// A row: label (+ param name) on the left, control on the right.
class ParamRow extends StatelessWidget {
  final String label;
  final String param;
  final String? help;
  final Widget control;
  const ParamRow(
      {super.key, required this.label, required this.param, this.help, required this.control});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(children: [
        Expanded(
          flex: 5,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(label, style: const TextStyle(color: Colors.white, fontSize: 14)),
            const SizedBox(height: 2),
            Text(help == null ? param : '$param · $help',
                style: const TextStyle(color: GcsUi.muted, fontSize: 11.5)),
          ]),
        ),
        const SizedBox(width: 12),
        Expanded(flex: 4, child: Align(alignment: Alignment.centerRight, child: control)),
      ]),
    );
  }
}

/// Result feedback for writes.
void setupToast(BuildContext context, String msg, {bool ok = true}) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor: ok ? const Color(0xFF14532D) : const Color(0xFF7F1D1D),
      behavior: SnackBarBehavior.floating,
      width: 460,
      duration: const Duration(seconds: 2),
    ));
}

Future<void> writeParam(BuildContext context, ParamStore params, String name, double v) async {
  final got = await params.set(name, v);
  if (!context.mounted) return;
  if (got == null) {
    setupToast(context, 'No answer from FC for $name', ok: false);
  } else {
    setupToast(context, '$name = ${fmtParam(got)} saved');
  }
}

String fmtParam(double v) {
  if (v == v.roundToDouble() && v.abs() < 1e9) return v.toInt().toString();
  var s = v.toStringAsFixed(4);
  s = s.replaceFirst(RegExp(r'0+$'), '');
  return s.endsWith('.') ? s.substring(0, s.length - 1) : s;
}

/// Dropdown bound to an integer-valued parameter.
class ParamDropdown extends StatelessWidget {
  final ParamStore params;
  final String name;
  final Map<int, String> options;
  final double width;
  const ParamDropdown(this.params, this.name, this.options, {super.key, this.width = 260});

  @override
  Widget build(BuildContext context) {
    final v = params[name];
    if (v == null) return ParamMissing(name, params);
    final cur = v.round();
    final items = Map<int, String>.from(options);
    if (!items.containsKey(cur)) items[cur] = 'Other ($cur)';
    return SizedBox(
      width: width,
      child: DropdownButtonFormField<int>(
        value: cur,
        isExpanded: true,
        dropdownColor: const Color(0xFF162033),
        decoration: _fieldDeco(),
        style: const TextStyle(color: Colors.white, fontSize: 14),
        items: items.entries
            .map((e) => DropdownMenuItem(value: e.key, child: Text(e.value, overflow: TextOverflow.ellipsis)))
            .toList(),
        onChanged: (nv) {
          if (nv != null && nv != cur) writeParam(context, params, name, nv.toDouble());
        },
      ),
    );
  }
}

InputDecoration _fieldDeco({String? suffix}) => InputDecoration(
      isDense: true,
      filled: true,
      fillColor: const Color(0xFF0B1220),
      suffixText: suffix,
      suffixStyle: const TextStyle(color: GcsUi.muted),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: GcsUi.stroke)),
      enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: GcsUi.stroke)),
      focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: GcsUi.accent)),
    );

/// Number field bound to a parameter. [scale] converts FC units to display
/// units (e.g. 0.01 shows RTL_ALT cm as metres).
class ParamNumber extends StatefulWidget {
  final ParamStore params;
  final String name;
  final String? unit;
  final double scale;
  final double width;
  const ParamNumber(this.params, this.name,
      {super.key, this.unit, this.scale = 1, this.width = 170});

  @override
  State<ParamNumber> createState() => _ParamNumberState();
}

class _ParamNumberState extends State<ParamNumber> {
  final _ctl = TextEditingController();
  final _focus = FocusNode();
  double? _shown;
  bool _saving = false;

  @override
  void dispose() {
    _ctl.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final d = double.tryParse(_ctl.text.trim());
    if (d == null) {
      setupToast(context, 'Not a number', ok: false);
      return;
    }
    setState(() => _saving = true);
    await writeParam(context, widget.params, widget.name, d / widget.scale);
    if (mounted) setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final v = widget.params[widget.name];
    if (v == null) return ParamMissing(widget.name, widget.params);
    final disp = v * widget.scale;
    if (_shown != disp && !_focus.hasFocus) {
      _shown = disp;
      _ctl.text = fmtParam(disp);
    }
    // compare as displayed (FC floats: 10.1 comes back as 10.100000381)
    final typed = double.tryParse(_ctl.text.trim());
    final dirty = typed == null || fmtParam(typed) != fmtParam(disp);
    return SizedBox(
      width: widget.width,
      child: TextField(
        controller: _ctl,
        focusNode: _focus,
        style: const TextStyle(color: Colors.white, fontSize: 14),
        keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
        decoration: _fieldDeco(suffix: widget.unit).copyWith(
          suffixIcon: _saving
              ? const Padding(
                  padding: EdgeInsets.all(12),
                  child: SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)))
              : IconButton(
                  icon: Icon(dirty ? Icons.save : Icons.check_circle,
                      size: 18, color: dirty ? GcsUi.warn : GcsUi.ok),
                  onPressed: dirty ? _save : null,
                  tooltip: dirty ? 'Write to FC' : 'Saved on FC',
                ),
        ),
        onChanged: (_) => setState(() {}),
        onSubmitted: (_) => _save(),
      ),
    );
  }
}

/// Checkbox list for a bitmask parameter.
class ParamBitmask extends StatelessWidget {
  final ParamStore params;
  final String name;
  final Map<int, String> bits; // bit value -> label
  const ParamBitmask(this.params, this.name, this.bits, {super.key});

  @override
  Widget build(BuildContext context) {
    final v = params[name];
    if (v == null) return ParamMissing(name, params);
    final cur = v.round();
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: bits.entries.map((e) {
        final on = cur & e.key != 0;
        return FilterChip(
          label: Text(e.value),
          selected: on,
          showCheckmark: true,
          checkmarkColor: Colors.black,
          selectedColor: GcsUi.accent,
          backgroundColor: const Color(0xFF0B1220),
          side: const BorderSide(color: GcsUi.stroke),
          labelStyle: TextStyle(color: on ? Colors.black : Colors.white, fontWeight: FontWeight.w600),
          onSelected: (sel) {
            final nv = sel ? (cur | e.key) : (cur & ~e.key);
            writeParam(context, params, name, nv.toDouble());
          },
        );
      }).toList(),
    );
  }
}

/// Small status pill.
class StatusPill extends StatelessWidget {
  final String text;
  final Color color;
  final IconData? icon;
  const StatusPill(this.text, this.color, {super.key, this.icon});
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: color.withValues(alpha: 0.5)),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null) ...[Icon(icon, size: 14, color: color), const SizedBox(width: 5)],
          Text(text, style: TextStyle(color: color, fontSize: 12.5, fontWeight: FontWeight.w700)),
        ]),
      );
}

ButtonStyle setupButton(Color c, {bool filled = true}) => ElevatedButton.styleFrom(
      backgroundColor: filled ? c : Colors.transparent,
      foregroundColor: filled ? Colors.black : c,
      disabledBackgroundColor: const Color(0xFF1E293B),
      disabledForegroundColor: GcsUi.muted,
      elevation: 0,
      side: filled ? null : BorderSide(color: c.withValues(alpha: 0.6)),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      textStyle: const TextStyle(fontWeight: FontWeight.w800, letterSpacing: 0.4),
    );
