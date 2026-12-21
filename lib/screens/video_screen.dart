import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

class VideoScreen extends StatefulWidget {
  const VideoScreen({super.key});

  @override
  State<VideoScreen> createState() => _VideoScreenState();
}

class _VideoScreenState extends State<VideoScreen> {
  late final Player _player;
  late final VideoController _controller;

  // Common drone RTSP URLs — change to match your camera
  final List<Map<String, String>> _presets = [
    {'name': 'H743 Camera',     'url': 'rtsp://192.168.4.1:8554/live'},
    {'name': 'Runcam Split',    'url': 'rtsp://192.168.0.1:554/live'},
    {'name': 'Caddx Vista',     'url': 'rtsp://192.168.42.1:8554/fpv'},
    {'name': 'Custom URL',      'url': ''},
  ];

  String _currentUrl = '';
  bool _isPlaying = false;
  bool _isConnecting = false;
  bool _isFullscreen = false;
  String _status = 'Not connected';
  final TextEditingController _urlController = TextEditingController();

  @override
  void initState() {
    super.initState();
    MediaKit.ensureInitialized();
    _player = Player();
    _controller = VideoController(_player);

    _player.stream.playing.listen((playing) {
      if (!mounted) return;
      setState(() {
        _isPlaying = playing;
        _isConnecting = false;
        _status = playing ? 'Streaming' : 'Stopped';
      });
    });

    _player.stream.error.listen((error) {
      if (!mounted) return;
      setState(() {
        _isConnecting = false;
        _isPlaying = false;
        _status = 'Error: $error';
      });
    });
  }

  Future<void> _connect(String url) async {
    if (url.isEmpty) return;

    setState(() {
      _isConnecting = true;
      _currentUrl = url;
      _status = 'Connecting...';
    });

    await _player.stop();
    await _player.open(Media(url));
  }

  void _disconnect() {
    _player.stop();
    setState(() {
      _isPlaying = false;
      _status = 'Disconnected';
    });
  }

  void _showUrlDialog() {
    _urlController.text = _currentUrl;
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: const Color(0xFF0D1421),
        title: const Text("RTSP Stream URL",
            style: TextStyle(color: Colors.white)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Presets
            ..._presets.map((p) => ListTile(
              dense: true,
              leading: const Icon(Icons.videocam,
                  color: Colors.cyanAccent, size: 18),
              title: Text(p['name']!,
                  style: const TextStyle(
                      color: Colors.white, fontSize: 13)),
              subtitle: Text(
                p['url']!.isEmpty ? 'Custom' : p['url']!,
                style: const TextStyle(
                    color: Colors.white38, fontSize: 11),
              ),
              onTap: () {
                if (p['url']!.isNotEmpty) {
                  Navigator.pop(context);
                  _connect(p['url']!);
                } else {
                  // Show custom URL input
                  setState(() {});
                }
              },
            )),

            const Divider(color: Colors.white12),

            // Custom URL input
            TextField(
              controller: _urlController,
              style: const TextStyle(
                  color: Colors.white, fontFamily: 'monospace'),
              decoration: InputDecoration(
                hintText: 'rtsp://192.168.x.x:8554/live',
                hintStyle: const TextStyle(color: Colors.white24),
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
              Navigator.pop(context);
              _connect(_urlController.text.trim());
            },
            child: const Text("Connect"),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _player.dispose();
    _urlController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: _isFullscreen
          ? null
          : AppBar(
              title: const Text("FPV Video Stream"),
              backgroundColor: const Color(0xFF0D1421),
              foregroundColor: Colors.white,
              actions: [
                // Status indicator
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 2),
                    decoration: BoxDecoration(
                      color: _isPlaying
                          ? Colors.green.shade900
                          : Colors.red.shade900,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      _status,
                      style: TextStyle(
                        color: _isPlaying
                            ? Colors.greenAccent
                            : Colors.redAccent,
                        fontSize: 12,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),

                // URL settings
                IconButton(
                  icon: const Icon(Icons.settings),
                  onPressed: _showUrlDialog,
                ),
              ],
            ),
      body: Column(
        children: [

          // Video player
          Expanded(
            flex: _isFullscreen ? 1 : 3,
            child: Stack(
              children: [
                // Video
                Center(
                  child: _currentUrl.isEmpty
                      ? Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(Icons.videocam_off,
                                color: Colors.white24, size: 64),
                            const SizedBox(height: 16),
                            const Text(
                              "No stream connected",
                              style: TextStyle(
                                  color: Colors.white38, fontSize: 16),
                            ),
                            const SizedBox(height: 8),
                            const Text(
                              "Tap the settings icon to enter RTSP URL",
                              style: TextStyle(
                                  color: Colors.white24, fontSize: 12),
                            ),
                            const SizedBox(height: 24),
                            ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: Colors.cyanAccent,
                                foregroundColor: Colors.black,
                              ),
                              icon: const Icon(Icons.videocam),
                              label: const Text("Connect Stream"),
                              onPressed: _showUrlDialog,
                            ),
                          ],
                        )
                      : Video(controller: _controller),
                ),

                // Connecting overlay
                if (_isConnecting)
                  Container(
                    color: Colors.black54,
                    child: const Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          CircularProgressIndicator(
                              color: Colors.cyanAccent),
                          SizedBox(height: 16),
                          Text("Connecting to stream...",
                              style: TextStyle(color: Colors.white)),
                        ],
                      ),
                    ),
                  ),

                // Fullscreen toggle
                Positioned(
                  top: 8,
                  right: 8,
                  child: IconButton(
                    icon: Icon(
                      _isFullscreen
                          ? Icons.fullscreen_exit
                          : Icons.fullscreen,
                      color: Colors.white70,
                    ),
                    onPressed: () =>
                        setState(() => _isFullscreen = !_isFullscreen),
                  ),
                ),

                // Recording indicator
                if (_isPlaying)
                  Positioned(
                    top: 8,
                    left: 8,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: Colors.black54,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: const BoxDecoration(
                              color: Colors.redAccent,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                          const Text("LIVE",
                              style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold)),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),

          // Controls
          if (!_isFullscreen)
            Container(
              color: const Color(0xFF0D1421),
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  // URL display
                  if (_currentUrl.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        _currentUrl,
                        style: const TextStyle(
                          color: Colors.white38,
                          fontSize: 11,
                          fontFamily: 'monospace',
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),

                  // Control buttons
                  Row(
                    children: [
                      // Connect/Disconnect
                      Expanded(
                        flex: 2,
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            minimumSize: const Size(0, 52),
                            backgroundColor: _isPlaying
                                ? Colors.red.shade700
                                : Colors.green.shade700,
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          icon: Icon(_isPlaying
                              ? Icons.stop
                              : Icons.play_arrow),
                          label: Text(
                            _isPlaying ? "Disconnect" : "Connect",
                            style: const TextStyle(
                                fontWeight: FontWeight.bold),
                          ),
                          onPressed: _isConnecting
                              ? null
                              : _isPlaying
                                  ? _disconnect
                                  : _showUrlDialog,
                        ),
                      ),

                      const SizedBox(width: 10),

                      // Change URL
                      Expanded(
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            minimumSize: const Size(0, 52),
                            backgroundColor: const Color(0xFF182335),
                            foregroundColor: Colors.cyanAccent,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          icon: const Icon(Icons.edit),
                          label: const Text("URL"),
                          onPressed: _showUrlDialog,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}