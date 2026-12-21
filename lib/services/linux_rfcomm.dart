import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Bluetooth Classic serial (SPP / RFCOMM) on Linux, straight through a
/// libc socket: no `sudo rfcomm bind`, no /dev/rfcomm0. Works with the
/// devices the user already paired in the system Bluetooth settings
/// (HC-05/HC-06 modules, FCs with built-in Bluetooth like MicoAir boards).
///
/// Blocking calls (connect, read) run in isolates; writes use MSG_DONTWAIT
/// so the UI never waits on a stalled radio link.
class LinuxRfcomm {
  static final _libc = DynamicLibrary.process();
  static final _socket = _libc.lookupFunction<Int32 Function(Int32, Int32, Int32),
      int Function(int, int, int)>('socket');
  static final _connect = _libc.lookupFunction<Int32 Function(Int32, Pointer<Uint8>, Uint32),
      int Function(int, Pointer<Uint8>, int)>('connect');
  static final _read = _libc.lookupFunction<IntPtr Function(Int32, Pointer<Uint8>, IntPtr),
      int Function(int, Pointer<Uint8>, int)>('read');
  static final _send = _libc.lookupFunction<IntPtr Function(Int32, Pointer<Uint8>, IntPtr, Int32),
      int Function(int, Pointer<Uint8>, int, int)>('send');
  static final _shutdown =
      _libc.lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>('shutdown');
  static final _close = _libc.lookupFunction<Int32 Function(Int32), int Function(int)>('close');

  static const _afBluetooth = 31, _sockStream = 1, _btprotoRfcomm = 3;
  static const _msgDontWait = 0x40, _msgNoSignal = 0x4000;

  /// Port names used for these links in the connection menu: "bt:AA:BB:..".
  static const prefix = 'bt:';
  static bool isBtPort(String port) => port.startsWith(prefix);

  /// Display names for paired devices, by port name (filled by [paired]).
  static final Map<String, String> names = {};

  final int _fd;
  final StreamController<Uint8List> _rx = StreamController();
  bool _closed = false;

  LinuxRfcomm._(this._fd);

  Stream<Uint8List> get stream => _rx.stream;

  /// Paired devices that offer the Serial Port profile, as "bt:MAC".
  static Future<List<String>> paired() async {
    if (!Platform.isLinux) return [];
    try {
      var r = await Process.run('bluetoothctl', ['devices', 'Paired']);
      var out = r.stdout as String;
      if (r.exitCode != 0 || !out.contains('Device ')) {
        r = await Process.run('bluetoothctl', ['paired-devices']); // older BlueZ
        out = r.stdout as String;
      }
      final ports = <String>[];
      for (final m in RegExp(r'^Device ((?:[0-9A-F]{2}:){5}[0-9A-F]{2}) ?(.*)$', multiLine: true)
          .allMatches(out)) {
        final mac = m.group(1)!;
        final info = await Process.run('bluetoothctl', ['info', mac]);
        if (!(info.stdout as String).contains('00001101-0000-1000-8000-00805f9b34fb')) continue;
        final port = '$prefix$mac';
        names[port] = (m.group(2) ?? '').trim().isEmpty ? mac : m.group(2)!.trim();
        ports.add(port);
      }
      return ports;
    } catch (_) {
      return []; // no bluetoothctl / BlueZ
    }
  }

  /// Connects to [port] ("bt:MAC") on RFCOMM [channel] (SPP modules use 1).
  /// Bluetooth paging can take several seconds; gives up after [timeout].
  static Future<LinuxRfcomm> open(String port,
      {int channel = 1, Duration timeout = const Duration(seconds: 12)}) async {
    final mac = port.substring(prefix.length);
    int fd = -1;
    // EBUSY (16): the previous link is still being torn down (quick
    // reconnect): wait a moment and try again.
    for (int attempt = 0; fd < 0; attempt++) {
      final connecting = Isolate.run(() => _connectFd(mac, channel));
      try {
        fd = await connecting.timeout(timeout);
      } on TimeoutException {
        connecting.then((lateFd) => _close(lateFd), onError: (_) {});
        throw OSError('${names[port] ?? mac}: no answer (is it powered and in range?)', 0);
      } on OSError catch (e) {
        if (e.errorCode != 16 || attempt >= 4) rethrow;
        await Future.delayed(const Duration(milliseconds: 1500));
      }
    }
    final s = LinuxRfcomm._(fd);
    final rp = ReceivePort();
    rp.listen((m) {
      if (m is TransferableTypedData) {
        if (!s._rx.isClosed) s._rx.add(m.materialize().asUint8List());
      } else {
        rp.close();
        s._closed = true;
        if (!s._rx.isClosed) s._rx.close();
      }
    });
    await Isolate.spawn(_reader, [rp.sendPort, fd]);
    return s;
  }

  /// Sends without blocking; a full send buffer (stalled link) drops the
  /// packet instead of freezing the app. Throws if the link is gone.
  void write(Uint8List data) {
    if (_closed) throw const OSError('bluetooth link closed', 0);
    final buf = calloc<Uint8>(data.length);
    try {
      buf.asTypedList(data.length).setAll(0, data);
      final n = _send(_fd, buf, data.length, _msgDontWait | _msgNoSignal);
      if (n < 0) {
        // EAGAIN (11) = buffer full: drop. Anything else: link lost.
        final errno = _errno();
        if (errno != 11) throw OSError('bluetooth send failed', errno);
      }
    } finally {
      calloc.free(buf);
    }
  }

  static final _errnoLoc = _libc.lookupFunction<Pointer<Int32> Function(),
      Pointer<Int32> Function()>('__errno_location');
  static int _errno() => _errnoLoc().value;

  /// Wakes the reader (shutdown) which then closes the socket.
  void close() {
    if (_closed) return;
    _closed = true;
    _shutdown(_fd, 2); // SHUT_RDWR
  }

  // ── isolate bodies ─────────────────────────────────────────
  static int _connectFd(String mac, int channel) {
    final fd = _socket(_afBluetooth, _sockStream, _btprotoRfcomm);
    if (fd < 0) throw OSError('no Bluetooth socket support', _errno());
    // struct sockaddr_rc { u16 family; u8 bdaddr[6] (reversed); u8 channel; } + pad
    final addr = calloc<Uint8>(10);
    try {
      addr.cast<Uint16>().value = _afBluetooth;
      final bytes = mac.split(':').map((h) => int.parse(h, radix: 16)).toList();
      for (int i = 0; i < 6; i++) {
        addr[2 + i] = bytes[5 - i];
      }
      addr[8] = channel;
      // The Dart VM's signals can interrupt connect (EINTR). The connection
      // then carries on in the kernel and calling connect again is not
      // allowed on RFCOMM (EBADFD), so wait for it with poll and read the
      // outcome from SO_ERROR.
      var e = 0;
      if (_connect(fd, addr, 10) != 0) {
        e = _errno();
        if (e == 4 || e == 115) e = _waitConnected(fd); // EINTR / EINPROGRESS
      }
      if (e == 0) return fd;
      _close(fd);
      throw OSError(e == 111 || e == 112 || e == 113 || e == 110
          ? 'Bluetooth device refused or not reachable'
          : 'Bluetooth connect failed', e);
    } finally {
      calloc.free(addr);
    }
  }

  static final _poll = _libc.lookupFunction<Int32 Function(Pointer<Uint8>, Uint64, Int32),
      int Function(Pointer<Uint8>, int, int)>('poll');
  static final _getsockopt = _libc.lookupFunction<
      Int32 Function(Int32, Int32, Int32, Pointer<Int32>, Pointer<Uint32>),
      int Function(int, int, int, Pointer<Int32>, Pointer<Uint32>)>('getsockopt');

  /// Waits (up to ~15 s) for an in-progress connect; returns its errno (0 = ok).
  static int _waitConnected(int fd) {
    final pfd = calloc<Uint8>(8); // struct pollfd { int fd; short events; short revents; }
    final err = calloc<Int32>();
    final len = calloc<Uint32>();
    try {
      final v = ByteData.sublistView(pfd.asTypedList(8));
      v.setInt32(0, fd, Endian.host);
      v.setInt16(4, 0x4, Endian.host); // POLLOUT
      final until = DateTime.now().add(const Duration(seconds: 15));
      while (DateTime.now().isBefore(until)) {
        v.setInt16(6, 0, Endian.host);
        final r = _poll(pfd, 1, 200);
        if (r < 0 && _errno() == 4) continue; // EINTR
        if (r <= 0) continue;
        len.value = 4;
        if (_getsockopt(fd, 1, 4, err, len) != 0) return _errno(); // SOL_SOCKET, SO_ERROR
        return err.value;
      }
      return 110; // ETIMEDOUT
    } finally {
      calloc.free(pfd);
      calloc.free(err);
      calloc.free(len);
    }
  }

  static void _reader(List args) {
    final send = args[0] as SendPort;
    final fd = args[1] as int;
    final buf = calloc<Uint8>(4096);
    while (true) {
      final n = _read(fd, buf, 4096);
      if (n < 0 && _errno() == 4) continue; // EINTR (VM signal): read again
      if (n <= 0) break; // closed, shut down or out of range
      send.send(TransferableTypedData.fromList([Uint8List.fromList(buf.asTypedList(n))]));
    }
    _close(fd);
    calloc.free(buf);
    send.send(null);
  }
}
