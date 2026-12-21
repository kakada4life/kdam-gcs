import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Minimal Windows COM-port driver (kernel32 through dart:ffi, no plugin).
///
/// Every blocking kernel32 call runs off the UI isolate, so a port that hangs
/// (e.g. a Bluetooth "Standard Serial over Bluetooth link" port with nothing
/// paired, whose CreateFile can block for seconds) never freezes the window:
///  * open: CreateFile + SetCommState in a short-lived isolate, with a timeout
///  * reads: a reader isolate looping on ReadFile
///  * writes: a writer isolate fed through a SendPort
class WinSerial {
  static final _k32 = DynamicLibrary.open('kernel32.dll');

  static final _createFile = _k32.lookupFunction<
      IntPtr Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, IntPtr),
      int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)>('CreateFileW');
  static final _getCommState = _k32.lookupFunction<Int32 Function(IntPtr, Pointer<Uint8>),
      int Function(int, Pointer<Uint8>)>('GetCommState');
  static final _setCommState = _k32.lookupFunction<Int32 Function(IntPtr, Pointer<Uint8>),
      int Function(int, Pointer<Uint8>)>('SetCommState');
  static final _setCommTimeouts = _k32.lookupFunction<Int32 Function(IntPtr, Pointer<Uint32>),
      int Function(int, Pointer<Uint32>)>('SetCommTimeouts');
  static final _purgeComm =
      _k32.lookupFunction<Int32 Function(IntPtr, Uint32), int Function(int, int)>('PurgeComm');
  static final _writeFile = _k32.lookupFunction<
      Int32 Function(IntPtr, Pointer<Uint8>, Uint32, Pointer<Uint32>, Pointer<Void>),
      int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)>('WriteFile');
  static final _readFile = _k32.lookupFunction<
      Int32 Function(IntPtr, Pointer<Uint8>, Uint32, Pointer<Uint32>, Pointer<Void>),
      int Function(int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<Void>)>('ReadFile');
  static final _sleep =
      _k32.lookupFunction<Void Function(Uint32), void Function(int)>('Sleep');
  static final _closeHandle =
      _k32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');

  final Pointer<Uint8> _stopFlag; // shared with the reader isolate
  final StreamController<Uint8List> _rx = StreamController();
  SendPort? _writer;
  bool _closed = false;

  WinSerial._(this._stopFlag);

  /// Data from the port. Closes when the port is closed or unplugged.
  Stream<Uint8List> get stream => _rx.stream;

  /// Ports that the registry says are Bluetooth virtual COM ports
  /// (filled by [ports]). Auto-connect skips them: opening one can take
  /// many seconds and they are almost never a flight controller.
  static final Set<String> bluetoothPorts = {};

  static final _adv = DynamicLibrary.open('advapi32.dll');
  static final _regOpenKeyEx = _adv.lookupFunction<
      Int32 Function(IntPtr, Pointer<Utf16>, Uint32, Uint32, Pointer<IntPtr>),
      int Function(int, Pointer<Utf16>, int, int, Pointer<IntPtr>)>('RegOpenKeyExW');
  static final _regEnumValue = _adv.lookupFunction<
      Int32 Function(IntPtr, Uint32, Pointer<Utf16>, Pointer<Uint32>, Pointer<Uint32>,
          Pointer<Uint32>, Pointer<Uint8>, Pointer<Uint32>),
      int Function(int, int, Pointer<Utf16>, Pointer<Uint32>, Pointer<Uint32>, Pointer<Uint32>,
          Pointer<Uint8>, Pointer<Uint32>)>('RegEnumValueW');
  static final _regCloseKey =
      _adv.lookupFunction<Int32 Function(IntPtr), int Function(int)>('RegCloseKey');

  /// COM ports present, from the registry (e.g. ["COM3", "COM7"]).
  /// Read directly through advapi32 (spawning reg.exe on every scan was slow).
  static Future<List<String>> ports() async {
    const hklm = -2147483646; // HKEY_LOCAL_MACHINE, sign-extended 0x80000002
    const keyRead = 0x20019;
    final out = <String>[];
    final found = <String>{};
    final keyName = r'HARDWARE\DEVICEMAP\SERIALCOMM'.toNativeUtf16();
    final hKey = calloc<IntPtr>();
    final name = calloc<Uint16>(256).cast<Utf16>();
    final nameLen = calloc<Uint32>();
    final type = calloc<Uint32>();
    final data = calloc<Uint8>(256);
    final dataLen = calloc<Uint32>();
    try {
      if (_regOpenKeyEx(hklm, keyName, 0, keyRead, hKey) != 0) return [];
      for (int i = 0; i < 256; i++) {
        nameLen.value = 256;
        dataLen.value = 256;
        if (_regEnumValue(hKey.value, i, name, nameLen, nullptr, type, data, dataLen) != 0) break;
        if (type.value != 1) continue; // REG_SZ
        final device = name.toDartString(length: nameLen.value);
        final com = data.cast<Utf16>().toDartString(length: dataLen.value ~/ 2).replaceAll('\x00', '');
        if (!RegExp(r'^COM\d+$').hasMatch(com)) continue;
        out.add(com);
        if (device.toLowerCase().contains('bth')) found.add(com);
      }
      _regCloseKey(hKey.value);
    } catch (_) {
      return [];
    } finally {
      for (final p in [keyName.cast<Void>(), hKey.cast<Void>(), name.cast<Void>(),
          nameLen.cast<Void>(), type.cast<Void>(), data.cast<Void>(), dataLen.cast<Void>()]) {
        calloc.free(p);
      }
    }
    bluetoothPorts
      ..clear()
      ..addAll(found);
    out.sort((a, b) => int.parse(a.substring(3)).compareTo(int.parse(b.substring(3))));
    return out;
  }

  /// Opens [name] ("COM5") as raw 8N1 at [baud]. Throws on failure or if the
  /// driver does not answer within [timeout].
  static Future<WinSerial> open(String name, int baud,
      {Duration timeout = const Duration(seconds: 3)}) async {
    final opening = Isolate.run(() => _openHandle(name, baud));
    final int h;
    try {
      h = await opening.timeout(timeout);
    } on TimeoutException {
      // if the driver ever answers, close the handle we no longer want
      opening.then((lateH) => _closeHandle(lateH), onError: (_) {});
      throw OSError('$name did not respond', 0);
    }

    final flag = calloc<Uint8>(1);
    final s = WinSerial._(flag);

    // writer isolate: WriteFile can wait up to 500 ms on a stalled port
    final writerReady = Completer<SendPort>();
    final writerPort = ReceivePort();
    writerPort.listen((m) {
      if (m is SendPort) {
        writerReady.complete(m);
      } else if (m == 'error') {
        s.close(); // port gone: the reader stops and closes the stream
      } else if (m == null) {
        writerPort.close();
      }
    });
    await Isolate.spawn(_writerMain, [writerPort.sendPort, h]);
    s._writer = await writerReady.future;

    final port = ReceivePort();
    port.listen((m) {
      if (m is TransferableTypedData) {
        if (!s._rx.isClosed) s._rx.add(m.materialize().asUint8List());
      } else {
        // reader ended (closed or unplugged): it already closed the handle
        port.close();
        calloc.free(flag);
        s._closed = true;
        s._writer?.send(null);
        s._writer = null;
        if (!s._rx.isClosed) s._rx.close();
      }
    });
    await Isolate.spawn(_reader, [port.sendPort, h, flag.address]);
    return s;
  }

  /// Queues [data] for the writer isolate; throws if the port is gone.
  void write(Uint8List data) {
    final w = _writer;
    if (_closed || w == null || _stopFlag.value != 0) {
      throw const OSError('port closed', 0);
    }
    w.send(TransferableTypedData.fromList([data]));
  }

  /// Stops the reader; it closes the handle within ~50 ms.
  void close() {
    if (_closed) return;
    _stopFlag.value = 1;
  }

  // ── isolate bodies ─────────────────────────────────────────
  static int _openHandle(String name, int baud) {
    final p = (r'\\.\' + name).toNativeUtf16();
    // GENERIC_READ|GENERIC_WRITE, no sharing, OPEN_EXISTING
    final h = _createFile(p, 0xC0000000, 0, nullptr, 3, 0, 0);
    calloc.free(p);
    if (h == -1 || h == 0) throw OSError('cannot open $name', 0);

    final dcb = calloc<Uint8>(28);
    try {
      dcb.cast<Uint32>().value = 28; // DCBlength
      if (_getCommState(h, dcb) == 0) throw const OSError('GetCommState failed', 0);
      final view = dcb.asTypedList(28);
      final b = ByteData.sublistView(view);
      b.setUint32(4, baud, Endian.little); // BaudRate
      // fBinary=1, fDtrControl=ENABLE (bit 4), fRtsControl=ENABLE (bit 12), no flow control
      b.setUint32(8, 0x1 | (1 << 4) | (1 << 12), Endian.little);
      view[18] = 8; // ByteSize
      view[19] = 0; // Parity NONE
      view[20] = 0; // StopBits ONE
      if (_setCommState(h, dcb) == 0) throw const OSError('SetCommState failed', 0);
    } catch (_) {
      _closeHandle(h);
      rethrow;
    } finally {
      calloc.free(dcb);
    }

    // ReadFile returns at once with whatever is buffered, or waits up to
    // 50 ms for the first byte. Writes give up after 500 ms.
    final to = calloc<Uint32>(5);
    to[0] = 0xFFFFFFFF;
    to[1] = 0xFFFFFFFF;
    to[2] = 50;
    to[3] = 0;
    to[4] = 500;
    _setCommTimeouts(h, to);
    calloc.free(to);
    _purgeComm(h, 0x0008 | 0x0004); // PURGE_RXCLEAR | PURGE_TXCLEAR
    return h;
  }

  static void _writerMain(List args) {
    final reply = args[0] as SendPort;
    final h = args[1] as int;
    final inbox = ReceivePort();
    reply.send(inbox.sendPort);
    final n = calloc<Uint32>();
    var buf = calloc<Uint8>(512);
    var cap = 512;
    inbox.listen((m) {
      if (m is! TransferableTypedData) {
        inbox.close();
        calloc.free(n);
        calloc.free(buf);
        reply.send(null);
        return;
      }
      final data = m.materialize().asUint8List();
      if (data.length > cap) {
        calloc.free(buf);
        cap = data.length;
        buf = calloc<Uint8>(cap);
      }
      buf.asTypedList(data.length).setAll(0, data);
      if (_writeFile(h, buf, data.length, n, nullptr) == 0) reply.send('error');
    });
  }

  static void _reader(List args) {
    final send = args[0] as SendPort;
    final h = args[1] as int;
    final stop = Pointer<Uint8>.fromAddress(args[2] as int);
    final buf = calloc<Uint8>(4096);
    final n = calloc<Uint32>();
    while (stop.value == 0) {
      if (_readFile(h, buf, 4096, n, nullptr) == 0) break; // unplugged
      final got = n.value;
      if (got > 0) {
        send.send(TransferableTypedData.fromList([Uint8List.fromList(buf.asTypedList(got))]));
        // ReadFile returns as soon as one USB packet (~64 bytes) is in, which
        // flooded the UI isolate with hundreds of tiny messages a second
        // (Linux reads big chunks). Let data pile up in the driver buffer for
        // a few ms so each message carries a batch: at most ~100 per second.
        _sleep(10);
      }
    }
    stop.value = 1;
    _closeHandle(h);
    calloc.free(buf);
    calloc.free(n);
    send.send(null);
  }
}
