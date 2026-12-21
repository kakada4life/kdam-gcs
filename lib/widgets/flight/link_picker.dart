import 'dart:io';

import 'package:flutter/material.dart';

import '../../services/bluetooth_service.dart';
import '../../services/win_serial.dart';
import '../../services/linux_rfcomm.dart';
import 'gcs_ui.dart';

enum LinkKind { auto, serial, udp, tcp }

/// How the app connects. [LinkKind.auto] = USB scan on desktop, WiFi UDP on
/// mobile. UDP/TCP are only ever used when the user picks them.
class LinkChoice {
  final LinkKind kind;
  final String port; // serial path / COM name
  final int baud;
  final String host;
  final int netPort;

  const LinkChoice.auto()
      : kind = LinkKind.auto,
        port = '',
        baud = 115200,
        host = '',
        netPort = 0;
  const LinkChoice.serial(this.port, this.baud)
      : kind = LinkKind.serial,
        host = '',
        netPort = 0;
  const LinkChoice.udp(this.host, this.netPort)
      : kind = LinkKind.udp,
        port = '',
        baud = 0;
  const LinkChoice.tcp(this.host, this.netPort)
      : kind = LinkKind.tcp,
        port = '',
        baud = 0;

  String get label => switch (kind) {
        LinkKind.auto => BluetoothService.isDesktop ? 'Auto (USB)' : 'Auto (WiFi)',
        LinkKind.serial => LinuxRfcomm.isBtPort(port)
            ? '${LinuxRfcomm.names[port] ?? port.substring(3)} (Bluetooth)'
            : '$port @ $baud',
        LinkKind.udp => 'UDP :$netPort',
        LinkKind.tcp => 'TCP $host:$netPort',
      };
}

/// Connection picker dialog. Returns null if cancelled.
Future<LinkChoice?> pickLink(BuildContext context, LinkChoice current) async {
  final ports = await BluetoothService.serialPorts(includeBluetooth: true);
  if (!context.mounted) return null;
  return showDialog<LinkChoice>(
    context: context,
    builder: (_) => _LinkDialog(current: current, ports: ports),
  );
}

class _LinkDialog extends StatefulWidget {
  final LinkChoice current;
  final List<String> ports;
  const _LinkDialog({required this.current, required this.ports});

  @override
  State<_LinkDialog> createState() => _LinkDialogState();
}

class _LinkDialogState extends State<_LinkDialog> {
  late LinkKind _kind = widget.current.kind;
  late String? _port = widget.ports.contains(widget.current.port)
      ? widget.current.port
      : (widget.ports.isEmpty ? null : widget.ports.first);
  late int _baud = widget.current.kind == LinkKind.serial ? widget.current.baud : 115200;
  late final _udpHost = TextEditingController(
      text: widget.current.kind == LinkKind.udp ? widget.current.host : BluetoothService.defaultHost);
  late final _udpPort = TextEditingController(
      text: '${widget.current.kind == LinkKind.udp ? widget.current.netPort : 14550}');
  late final _tcpHost = TextEditingController(
      text: widget.current.kind == LinkKind.tcp ? widget.current.host : '127.0.0.1');
  late final _tcpPort = TextEditingController(
      text: '${widget.current.kind == LinkKind.tcp ? widget.current.netPort : 5760}');

  static String _portLabel(String p) {
    if (LinuxRfcomm.isBtPort(p)) return '${LinuxRfcomm.names[p] ?? p.substring(3)} (Bluetooth)';
    if (WinSerial.bluetoothPorts.contains(p)) return '$p (Bluetooth)';
    return p;
  }

  static const _bauds = [57600, 115200, 230400, 460800, 921600];

  @override
  void dispose() {
    for (final c in [_udpHost, _udpPort, _tcpHost, _tcpPort]) {
      c.dispose();
    }
    super.dispose();
  }

  LinkChoice? _result() {
    switch (_kind) {
      case LinkKind.auto:
        return const LinkChoice.auto();
      case LinkKind.serial:
        return _port == null ? null : LinkChoice.serial(_port!, _baud);
      case LinkKind.udp:
        final p = int.tryParse(_udpPort.text.trim());
        final h = _udpHost.text.trim();
        if (p == null || p <= 0 || p > 65535 || InternetAddress.tryParse(h) == null) return null;
        return LinkChoice.udp(h, p);
      case LinkKind.tcp:
        final p = int.tryParse(_tcpPort.text.trim());
        final h = _tcpHost.text.trim();
        if (p == null || p <= 0 || p > 65535 || h.isEmpty) return null;
        return LinkChoice.tcp(h, p);
    }
  }

  Widget _option(LinkKind k, String title, String sub, [Widget? extra]) {
    final sel = _kind == k;
    return GestureDetector(
      onTap: () => setState(() => _kind = k),
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.fromLTRB(8, 8, 12, 8),
        decoration: BoxDecoration(
          color: sel ? GcsUi.accent.withValues(alpha: 0.10) : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: sel ? GcsUi.accent : GcsUi.stroke),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(sel ? Icons.radio_button_checked : Icons.radio_button_off,
              color: sel ? GcsUi.accent : GcsUi.muted, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title,
                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
              const SizedBox(height: 2),
              Text(sub, style: const TextStyle(color: GcsUi.muted, fontSize: 12)),
              if (sel && extra != null) ...[const SizedBox(height: 14), extra],
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _field(TextEditingController c, String label, {double width = 150}) => SizedBox(
        width: width,
        child: TextField(
          controller: c,
          onChanged: (_) => setState(() {}),
          style: const TextStyle(color: Colors.white),
          decoration: InputDecoration(
            isDense: true,
            labelText: label,
            labelStyle: const TextStyle(color: GcsUi.muted),
            border: const OutlineInputBorder(),
          ),
        ),
      );

  Widget _dropdown<T>(T? value, List<T> items, String Function(T) text, ValueChanged<T?> on) =>
      DropdownButton<T>(
        value: value,
        isDense: true,
        dropdownColor: GcsUi.bg,
        style: const TextStyle(color: Colors.white),
        items: [for (final i in items) DropdownMenuItem(value: i, child: Text(text(i)))],
        onChanged: on,
      );

  @override
  Widget build(BuildContext context) {
    final desktop = BluetoothService.isDesktop;
    final firewallNote = Platform.isWindows
        ? '\nWindows will ask once for firewall access: allow Private networks only.'
        : '';
    return Dialog(
      backgroundColor: GcsUi.bg,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: const BorderSide(color: GcsUi.stroke)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460, maxHeight: 640),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('Connection',
                style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w700)),
            const SizedBox(height: 14),
            Flexible(
              child: SingleChildScrollView(
                child: Column(children: [
                  _option(
                      LinkKind.auto,
                      desktop ? 'Auto (USB)' : 'Auto (WiFi)',
                      desktop
                          ? 'Scans USB serial ports for MAVLink. No network access.'
                          : 'Listens for the drone on WiFi UDP 14550.'),
                  if (desktop)
                    _option(
                      LinkKind.serial,
                      'Serial port',
                      widget.ports.isEmpty
                          ? 'No serial ports found.'
                          : 'A specific port and baud rate (FC on USB, SiK / LoRa radio).',
                      widget.ports.isEmpty
                          ? null
                          : Row(children: [
                              _dropdown<String>(
                                  _port,
                                  widget.ports,
                                  _portLabel,
                                  (v) => setState(() => _port = v)),
                              const SizedBox(width: 16),
                              _dropdown<int>(_baud, _bauds, (b) => '$b',
                                  (v) => setState(() => _baud = v ?? 115200)),
                            ]),
                    ),
                  _option(
                    LinkKind.udp,
                    'WiFi / UDP',
                    'Listens on a UDP port (DroneLink bridge, ESP8266/ESP32 telemetry, SITL).$firewallNote',
                    Wrap(spacing: 10, runSpacing: 10, children: [
                      _field(_udpHost, 'Drone address'),
                      _field(_udpPort, 'Listen port', width: 110),
                    ]),
                  ),
                  _option(
                    LinkKind.tcp,
                    'TCP',
                    'Connects out to a TCP server (SITL tcp:5760, bridges in TCP mode).',
                    Wrap(spacing: 10, runSpacing: 10, children: [
                      _field(_tcpHost, 'Host'),
                      _field(_tcpPort, 'Port', width: 110),
                    ]),
                  ),
                ]),
              ),
            ),
            const SizedBox(height: 8),
            Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel', style: TextStyle(color: GcsUi.muted)),
              ),
              const SizedBox(width: 8),
              ElevatedButton(
                onPressed: _result() == null ? null : () => Navigator.pop(context, _result()),
                style: ElevatedButton.styleFrom(
                    backgroundColor: GcsUi.accent, foregroundColor: Colors.black),
                child: const Text('CONNECT', style: TextStyle(fontWeight: FontWeight.w800)),
              ),
            ]),
          ]),
        ),
      ),
    );
  }
}
