import 'dart:async';
import 'package:flutter/material.dart';
import '../services/bluetooth_service.dart';

class ParamScreen extends StatefulWidget {
  final BluetoothService bluetooth;

  const ParamScreen({super.key, required this.bluetooth});

  @override
  State<ParamScreen> createState() => _ParamScreenState();
}

class _ParamScreenState extends State<ParamScreen> {
  final Map<String, double> _params = {};
  final Map<String, double> _editedParams = {};
  StreamSubscription? _sub;

  bool _loading = false;
  int _received = 0;
  int _total = 0;
  String _search = '';
  String _status = '';

  final TextEditingController _searchController = TextEditingController();

  @override
  void initState() {
    super.initState();

    _sub = widget.bluetooth.telemetryStream.listen((data) {
      if (!mounted) return;

      // PARAM_VALUE (type: param_value)
      if (data['type'] == 'param_value') {
        final id    = data['PARAM_ID'] as String;
        final value = data['PARAM_VALUE'] as double;
        final count = (data['PARAM_COUNT'] as double).toInt();

        setState(() {
          _params[id] = value;
          _total = count;
          _received = _params.length;

          if (_received >= _total && _loading) {
            _loading = false;
            _status = "Loaded $_received parameters";
          }
        });
      }

      // COMMAND_ACK
      if (data['type'] == 'command_ack') {
        setState(() {
          _status = "ACK: ${data['STATUS']}";
        });
      }
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  // Request all parameters from drone
  void _requestAllParams() {
    if (!widget.bluetooth.isConnected) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text("Drone not connected"),
          backgroundColor: Colors.red,
        ),
      );
      return;
    }

    setState(() {
      _params.clear();
      _editedParams.clear();
      _loading = true;
      _received = 0;
      _total = 0;
      _status = "Requesting parameters...";
    });

    widget.bluetooth.sendParamRequestList();
  }

  // Write a single parameter to drone
  void _writeParam(String paramId, double value) {
    if (!widget.bluetooth.isConnected) return;

    widget.bluetooth.sendParamSet(paramId, value);

    setState(() {
      _params[paramId] = value;
      _editedParams.remove(paramId);
      _status = "Written: $paramId = $value";
    });

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: Colors.green.shade800,
        content: Text("$paramId set to $value"),
      ),
    );
  }

  // Show edit dialog for a parameter
  void _showEditDialog(String paramId, double currentValue) {
    final controller =
        TextEditingController(text: currentValue.toStringAsFixed(4));

    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: const Color(0xFF0D1421),
        title: Text(
          paramId,
          style: const TextStyle(
            color: Colors.cyanAccent,
            fontFamily: 'monospace',
            fontSize: 16,
          ),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              "Current: $currentValue",
              style: const TextStyle(color: Colors.white54, fontSize: 13),
            ),
            const SizedBox(height: 12),
            const Text(
              "New value",
              style: TextStyle(color: Colors.white54, fontSize: 12),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: controller,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true, signed: true),
              style: const TextStyle(
                color: Colors.white,
                fontFamily: 'monospace',
              ),
              autofocus: true,
              decoration: InputDecoration(
                filled: true,
                fillColor: const Color(0xFF182335),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text("Cancel",
                style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.cyanAccent,
              foregroundColor: Colors.black,
            ),
            onPressed: () {
              final newValue = double.tryParse(controller.text);
              if (newValue == null) return;
              Navigator.pop(context);
              _writeParam(paramId, newValue);
            },
            child: const Text("Write"),
          ),
        ],
      ),
    );
  }

  List<MapEntry<String, double>> get _filteredParams {
    final entries = _params.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));

    if (_search.isEmpty) return entries;
    return entries
        .where((e) => e.key.toUpperCase().contains(_search.toUpperCase()))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _loading
              ? "Loading... $_received/$_total"
              : "Parameters (${_params.length})",
        ),
        backgroundColor: const Color(0xFF0D1421),
        foregroundColor: Colors.white,
        actions: [
          // Refresh
          IconButton(
            tooltip: "Load parameters",
            icon: _loading
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.refresh),
            onPressed: _loading ? null : _requestAllParams,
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

            // Status bar
            if (_status.isNotEmpty)
              Container(
                width: double.infinity,
                color: const Color(0xFF0D1421),
                padding: const EdgeInsets.symmetric(
                    horizontal: 16, vertical: 6),
                child: Text(
                  _status,
                  style: const TextStyle(
                      color: Colors.cyanAccent, fontSize: 12),
                ),
              ),

            // Loading progress bar
            if (_loading && _total > 0)
              LinearProgressIndicator(
                value: _received / _total,
                backgroundColor: Colors.white12,
                valueColor:
                    const AlwaysStoppedAnimation(Colors.cyanAccent),
              ),

            // Search bar
            if (_params.isNotEmpty)
              Container(
                color: const Color(0xFF0D1421),
                padding: const EdgeInsets.all(12),
                child: TextField(
                  controller: _searchController,
                  style: const TextStyle(color: Colors.white),
                  onChanged: (v) => setState(() => _search = v),
                  decoration: InputDecoration(
                    hintText: "Search parameters...",
                    hintStyle:
                        const TextStyle(color: Colors.white38),
                    prefixIcon: const Icon(Icons.search,
                        color: Colors.white38),
                    suffixIcon: _search.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear,
                                color: Colors.white38),
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _search = '');
                            },
                          )
                        : null,
                    filled: true,
                    fillColor: const Color(0xFF182335),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),

            // Empty state
            if (_params.isEmpty && !_loading)
              Expanded(
                child: Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Icon(Icons.settings,
                          color: Colors.white24, size: 60),
                      const SizedBox(height: 16),
                      const Text(
                        "No parameters loaded",
                        style: TextStyle(
                            color: Colors.white54, fontSize: 16),
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        "Connect to drone and tap refresh",
                        style: TextStyle(
                            color: Colors.white38, fontSize: 13),
                      ),
                      const SizedBox(height: 24),
                      ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.cyanAccent,
                          foregroundColor: Colors.black,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 24, vertical: 12),
                        ),
                        icon: const Icon(Icons.download),
                        label: const Text("Load Parameters"),
                        onPressed: _requestAllParams,
                      ),
                    ],
                  ),
                ),
              ),

            // Parameter list
            if (_params.isNotEmpty)
              Expanded(
                child: ListView.builder(
                  padding: const EdgeInsets.all(8),
                  itemCount: _filteredParams.length,
                  itemBuilder: (context, index) {
                    final entry = _filteredParams[index];
                    final paramId = entry.key;
                    final value = entry.value;
                    final isEdited = _editedParams.containsKey(paramId);

                    return Container(
                      margin: const EdgeInsets.only(bottom: 4),
                      decoration: BoxDecoration(
                        color: const Color(0xFF111827),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: isEdited
                              ? Colors.orange.withOpacity(0.5)
                              : Colors.white.withOpacity(0.05),
                        ),
                      ),
                      child: ListTile(
                        dense: true,
                        title: Text(
                          paramId,
                          style: TextStyle(
                            color: isEdited
                                ? Colors.orange
                                : Colors.cyanAccent,
                            fontFamily: 'monospace',
                            fontSize: 13,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              value.toStringAsFixed(4),
                              style: const TextStyle(
                                color: Colors.white70,
                                fontFamily: 'monospace',
                                fontSize: 13,
                              ),
                            ),
                            const SizedBox(width: 8),
                            const Icon(
                              Icons.edit,
                              color: Colors.white24,
                              size: 16,
                            ),
                          ],
                        ),
                        onTap: () => _showEditDialog(paramId, value),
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