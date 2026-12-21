import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import '../services/bluetooth_service.dart';

class LogScreen extends StatefulWidget {
  final BluetoothService bluetooth;
  const LogScreen({super.key, required this.bluetooth});

  @override
  State<LogScreen> createState() => _LogScreenState();
}

class _LogScreenState extends State<LogScreen> {
  StreamSubscription? _sub;
  final List<String> _logLines = [];
  bool _recording = false;
  File? _logFile;
  IOSink? _sink;
  DateTime? _startTime;
  int _lineCount = 0;

  @override
  void initState() {
    super.initState();
    _sub = widget.bluetooth.telemetryStream.listen(_onTelemetry);
  }

  void _onTelemetry(Map<String, dynamic> data) {
    if (!_recording) return;
    if (!mounted) return;

    // Skip events
    if (data['event'] != null) return;

    final now = DateTime.now();
    final elapsed = _startTime != null
        ? now.difference(_startTime!).inMilliseconds
        : 0;

    // Build CSV line
    final type = data['type'] ?? 'unknown';
    final values = data.entries
        .where((e) => e.key != 'type')
        .map((e) => '${e.key}=${e.value}')
        .join(',');

    final line =
        '$elapsed,$type,$values';

    setState(() {
      _logLines.insert(0, line);
      if (_logLines.length > 200) _logLines.removeLast();
      _lineCount++;
    });

    // Write to file
    _sink?.writeln(line);
  }

  Future<void> _startRecording() async {
    try {
      final dir = await getExternalStorageDirectory() ??
          await getApplicationDocumentsDirectory();

      final timestamp = DateTime.now()
          .toIso8601String()
          .replaceAll(':', '-')
          .replaceAll('.', '-');

      _logFile = File('${dir.path}/drone_log_$timestamp.csv');
      _sink = _logFile!.openWrite();

      // CSV header
      _sink!.writeln(
          'elapsed_ms,type,data');

      setState(() {
        _recording = true;
        _startTime = DateTime.now();
        _lineCount = 0;
        _logLines.clear();
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.green.shade800,
          content: Text("Recording: ${_logFile!.path}"),
        ),
      );
    } catch (e) {
      debugPrint("Log start error: $e");
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.red,
          content: Text("Error: $e"),
        ),
      );
    }
  }

  Future<void> _stopRecording() async {
    await _sink?.flush();
    await _sink?.close();
    _sink = null;

    setState(() => _recording = false);

    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: Colors.blue.shade800,
        content: Text(
          "Saved: $_lineCount lines → ${_logFile?.path ?? ''}",
        ),
      ),
    );
  }

  Future<void> _loadExistingLogs() async {
    try {
      final dir = await getExternalStorageDirectory() ??
          await getApplicationDocumentsDirectory();

      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.csv'))
          .toList()
        ..sort((a, b) => b.path.compareTo(a.path));

      if (!mounted) return;

      showDialog(
        context: context,
        builder: (_) => AlertDialog(
          backgroundColor: const Color(0xFF0D1421),
          title: const Text("Saved Logs",
              style: TextStyle(color: Colors.white)),
          content: SizedBox(
            width: double.maxFinite,
            height: 300,
            child: files.isEmpty
                ? const Center(
                    child: Text("No logs found",
                        style: TextStyle(color: Colors.white54)))
                : ListView.builder(
                    itemCount: files.length,
                    itemBuilder: (_, i) {
                      final file = files[i];
                      final name =
                          file.path.split('/').last;
                      final size =
                          file.lengthSync();
                      return ListTile(
                        leading: const Icon(
                            Icons.description,
                            color: Colors.cyanAccent),
                        title: Text(name,
                            style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12)),
                        subtitle: Text(
                          "${(size / 1024).toStringAsFixed(1)} KB",
                          style: const TextStyle(
                              color: Colors.white38,
                              fontSize: 11),
                        ),
                        trailing: IconButton(
                          icon: const Icon(Icons.delete,
                              color: Colors.redAccent,
                              size: 18),
                          onPressed: () {
                            file.deleteSync();
                            Navigator.pop(context);
                          },
                        ),
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text("Close",
                  style: TextStyle(color: Colors.white54)),
            ),
          ],
        ),
      );
    } catch (e) {
      debugPrint("Load logs error: $e");
    }
  }

  String get _elapsed {
    if (_startTime == null) return "00:00";
    final diff = DateTime.now().difference(_startTime!);
    final m = diff.inMinutes.toString().padLeft(2, '0');
    final s = (diff.inSeconds % 60).toString().padLeft(2, '0');
    return "$m:$s";
  }

  @override
  void dispose() {
    _sink?.close();
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_recording
            ? "Recording $_elapsed — $_lineCount lines"
            : "Telemetry Log"),
        backgroundColor: const Color(0xFF0D1421),
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            tooltip: "Saved logs",
            icon: const Icon(Icons.folder_open),
            onPressed: _loadExistingLogs,
          ),
        ],
      ),
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFF050A12),
              Color(0xFF0B1220),
              Color(0xFF121C2D),
            ],
          ),
        ),
        child: Column(
          children: [

            // Record button
            Padding(
              padding: const EdgeInsets.all(16),
              child: SizedBox(
                width: double.infinity,
                height: 60,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: _recording
                        ? Colors.red.shade700
                        : Colors.green.shade700,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                  ),
                  icon: Icon(_recording
                      ? Icons.stop
                      : Icons.fiber_manual_record),
                  label: Text(
                    _recording
                        ? "STOP RECORDING"
                        : "START RECORDING",
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  onPressed: _recording
                      ? _stopRecording
                      : _startRecording,
                ),
              ),
            ),

            // Recording indicator
            if (_recording)
              Container(
                margin: const EdgeInsets.symmetric(horizontal: 16),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.red.shade900.withOpacity(0.3),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                      color: Colors.redAccent.withOpacity(0.5)),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.circle,
                        color: Colors.redAccent, size: 12),
                    const SizedBox(width: 8),
                    Text(
                      "RECORDING  $_elapsed",
                      style: const TextStyle(
                        color: Colors.redAccent,
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      "$_lineCount lines",
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),

            const SizedBox(height: 12),

            // Log header
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  const Icon(Icons.list,
                      color: Colors.white38, size: 14),
                  const SizedBox(width: 6),
                  const Text("Live telemetry",
                      style: TextStyle(
                          color: Colors.white38, fontSize: 12)),
                  const Spacer(),
                  if (_logLines.isNotEmpty)
                    TextButton(
                      onPressed: () =>
                          setState(() => _logLines.clear()),
                      child: const Text("Clear",
                          style: TextStyle(
                              color: Colors.white38,
                              fontSize: 11)),
                    ),
                ],
              ),
            ),

            // Live log
            Expanded(
              child: _logLines.isEmpty
                  ? const Center(
                      child: Text(
                        "Start recording to see live telemetry",
                        style: TextStyle(
                            color: Colors.white38, fontSize: 13),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.all(8),
                      itemCount: _logLines.length,
                      itemBuilder: (_, i) {
                        final parts = _logLines[i].split(',');
                        final elapsed = parts[0];
                        final type = parts.length > 1
                            ? parts[1]
                            : '';

                        Color typeColor = Colors.white38;
                        if (type == 'position') {
                          typeColor = Colors.greenAccent;
                        } else if (type == 'heartbeat') {
                          typeColor = Colors.cyanAccent;
                        } else if (type == 'battery' ||
                            type == 'sys_status') {
                          typeColor = Colors.orangeAccent;
                        } else if (type == 'attitude') {
                          typeColor = Colors.purpleAccent;
                        } else if (type == 'statustext') {
                          typeColor = Colors.redAccent;
                        }

                        return Container(
                          margin: const EdgeInsets.only(bottom: 2),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 5),
                          decoration: BoxDecoration(
                            color: const Color(0xFF111827),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Row(
                            children: [
                              Text(
                                "${elapsed}ms",
                                style: const TextStyle(
                                  color: Colors.white24,
                                  fontSize: 10,
                                  fontFamily: 'monospace',
                                ),
                              ),
                              const SizedBox(width: 8),
                              Container(
                                padding:
                                    const EdgeInsets.symmetric(
                                        horizontal: 5,
                                        vertical: 1),
                                decoration: BoxDecoration(
                                  color: typeColor
                                      .withOpacity(0.15),
                                  borderRadius:
                                      BorderRadius.circular(4),
                                ),
                                child: Text(
                                  type,
                                  style: TextStyle(
                                    color: typeColor,
                                    fontSize: 9,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  parts.sublist(2).join(','),
                                  style: const TextStyle(
                                    color: Colors.white54,
                                    fontSize: 10,
                                    fontFamily: 'monospace',
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}