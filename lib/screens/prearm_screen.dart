import 'dart:async';
import 'package:flutter/material.dart';
import '../services/bluetooth_service.dart';

class PrearmScreen extends StatefulWidget {
  final BluetoothService bluetooth;
  const PrearmScreen({super.key, required this.bluetooth});

  @override
  State<PrearmScreen> createState() => _PrearmScreenState();
}

class _PrearmScreenState extends State<PrearmScreen> {
  StreamSubscription? _sub;
  final List<Map<String, dynamic>> _messages = [];
  bool _allGood = false;

  final Map<String, bool> _checks = {
    'GPS':        false,
    'EKF':        false,
    'Battery':    false,
    'RC':         false,
    'Gyro':       false,
    'Compass':    false,
    'Barometer':  false,
    'Arming':     false,
  };

  @override
  void initState() {
    super.initState();

    _sub = widget.bluetooth.telemetryStream.listen((data) {
      if (!mounted) return;

      // STATUSTEXT messages
      if (data['type'] == 'statustext') {
        final text     = data['STATUS'] as String;
        final severity = (data['SEVERITY'] as double).toInt();

        setState(() {
          _messages.insert(0, {
            'text':     text,
            'severity': severity,
            'label':    data['SEVERITY_TEXT'],
            'time':     DateTime.now(),
          });

          // Keep last 50 messages
          if (_messages.length > 50) _messages.removeLast();

          // Parse pre-arm check results from text
          _parsePrearmText(text, severity);
        });
      }

      // EKF status
      if (data['type'] == 'ekf_status') {
        setState(() {
          _checks['EKF'] = data['EKF_OK'] == 1.0;
          _updateAllGood();
        });
      }

      // GPS
      if (data.containsKey('SAT') && data.containsKey('FIX')) {
        setState(() {
          final fix  = (data['FIX'] as double).toInt();
          final sats = (data['SAT'] as double).toInt();
          _checks['GPS'] = fix >= 3 && sats >= 6;
          _updateAllGood();
        });
      }

      // Battery
      if (data.containsKey('BAT')) {
        setState(() {
          _checks['Battery'] = (data['BAT'] as double) >= 10.5;
          _updateAllGood();
        });
      }

      // Heartbeat — armed means pre-arm passed
      if (data['type'] == 'heartbeat') {
        final armed = (data['ARM'] as double) == 1.0;
        if (armed) {
          setState(() {
            _checks.updateAll((k, v) => true);
            _allGood = true;
          });
        }
      }
    });

    // Request pre-arm check by sending heartbeat request
    widget.bluetooth.sendHeartbeat();
  }

  void _parsePrearmText(String text, int severity) {
    final lower = text.toLowerCase();

    // GPS checks
    if (lower.contains('gps')) {
      _checks['GPS'] = severity >= 6; // INFO or DEBUG = good
    }
    // EKF checks
    if (lower.contains('ekf')) {
      _checks['EKF'] = !lower.contains('bad') &&
          !lower.contains('error') &&
          !lower.contains('fail');
    }
    // Compass
    if (lower.contains('compass') || lower.contains('mag')) {
      _checks['Compass'] = !lower.contains('fail') &&
          !lower.contains('error') &&
          !lower.contains('bad');
    }
    // Gyro / IMU
    if (lower.contains('gyro') || lower.contains('imu')) {
      _checks['Gyro'] = !lower.contains('fail') &&
          !lower.contains('error');
    }
    // Baro
    if (lower.contains('baro') || lower.contains('barometer')) {
      _checks['Barometer'] = !lower.contains('fail') &&
          !lower.contains('error');
    }
    // RC
    if (lower.contains('rc') || lower.contains('radio')) {
      _checks['RC'] = !lower.contains('fail') &&
          !lower.contains('not') &&
          !lower.contains('lost');
    }
    // Arming
    if (lower.contains('arm')) {
      _checks['Arming'] = lower.contains('ready') ||
          lower.contains('armed') ||
          severity >= 6;
    }

    _updateAllGood();
  }

  void _updateAllGood() {
    _allGood = _checks.values.every((v) => v);
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Color _severityColor(int severity) {
    switch (severity) {
      case 0:
      case 1:
      case 2:
        return Colors.redAccent;
      case 3:
        return Colors.red;
      case 4:
        return Colors.orangeAccent;
      case 5:
        return Colors.yellowAccent;
      case 6:
        return Colors.greenAccent;
      default:
        return Colors.white54;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text("Pre-Arm Checks"),
        backgroundColor: const Color(0xFF0D1421),
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            tooltip: "Refresh",
            icon: const Icon(Icons.refresh),
            onPressed: () {
              setState(() {
                _messages.clear();
                _checks.updateAll((k, v) => false);
                _allGood = false;
              });
              widget.bluetooth.sendHeartbeat();
            },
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

            // Overall status banner
            Container(
              width: double.infinity,
              margin: const EdgeInsets.all(16),
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: _allGood
                    ? Colors.green.shade900
                    : Colors.red.shade900,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: _allGood
                      ? Colors.greenAccent
                      : Colors.redAccent,
                  width: 1.5,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    _allGood
                        ? Icons.check_circle
                        : Icons.cancel,
                    color: _allGood
                        ? Colors.greenAccent
                        : Colors.redAccent,
                    size: 32,
                  ),
                  const SizedBox(width: 12),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _allGood
                            ? "READY TO ARM"
                            : "NOT READY",
                        style: TextStyle(
                          color: _allGood
                              ? Colors.greenAccent
                              : Colors.redAccent,
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        _allGood
                            ? "All pre-arm checks passed"
                            : "Fix issues before arming",
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),

            // Check items grid
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: GridView.count(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                crossAxisCount: 4,
                crossAxisSpacing: 8,
                mainAxisSpacing: 8,
                childAspectRatio: 1.1,
                children: _checks.entries.map((entry) {
                  return Container(
                    decoration: BoxDecoration(
                      color: const Color(0xFF111827),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: entry.value
                            ? Colors.greenAccent.withOpacity(0.5)
                            : Colors.redAccent.withOpacity(0.3),
                      ),
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          entry.value
                              ? Icons.check_circle
                              : Icons.error_outline,
                          color: entry.value
                              ? Colors.greenAccent
                              : Colors.redAccent,
                          size: 22,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          entry.key,
                          style: TextStyle(
                            color: entry.value
                                ? Colors.greenAccent
                                : Colors.redAccent,
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  );
                }).toList(),
              ),
            ),

            const SizedBox(height: 12),

            // Divider
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Icon(Icons.message, color: Colors.white38, size: 14),
                  SizedBox(width: 6),
                  Text(
                    "Flight controller messages",
                    style: TextStyle(color: Colors.white38, fontSize: 12),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 8),

            // STATUSTEXT message log
            Expanded(
              child: _messages.isEmpty
                  ? const Center(
                      child: Text(
                        "Waiting for messages from drone...",
                        style: TextStyle(
                            color: Colors.white38, fontSize: 13),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      itemCount: _messages.length,
                      itemBuilder: (context, i) {
                        final msg = _messages[i];
                        final color =
                            _severityColor(msg['severity'] as int);
                        final time = msg['time'] as DateTime;
                        return Container(
                          margin: const EdgeInsets.only(bottom: 4),
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 8),
                          decoration: BoxDecoration(
                            color: const Color(0xFF111827),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                                color: color.withOpacity(0.3)),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: color.withOpacity(0.15),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  msg['label'] as String,
                                  style: TextStyle(
                                    color: color,
                                    fontSize: 9,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  msg['text'] as String,
                                  style: const TextStyle(
                                    color: Colors.white70,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                              Text(
                                "${time.hour.toString().padLeft(2, '0')}:"
                                "${time.minute.toString().padLeft(2, '0')}:"
                                "${time.second.toString().padLeft(2, '0')}",
                                style: const TextStyle(
                                  color: Colors.white24,
                                  fontSize: 10,
                                  fontFamily: 'monospace',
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