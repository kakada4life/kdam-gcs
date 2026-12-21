import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Minimal Windows COM-port driver (kernel32 through dart:ffi, no plugin).
///
/// Reads run in a background isolate (ReadFile blocks); writes are done
/// directly from the UI isolate on the same handle.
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
  static final _closeHandle =
      _k32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');

  final int _handle;
  final Pointer<Uint8> _stopFlag; // shared with the reader isolate
  final StreamController<Uint8List> _rx = StreamController();
  bool _closed = false;

  WinSerial._(this._handle, this._stopFlag);

  /// Data from the port. Closes when the port is closed or unplugged.
  Stream<Uint8List> get stream => _rx.stream;

  /// COM ports present, from the registry (e.g. ["COM3", "COM7"]).
  static Future<List<String>> ports() async {
    try {
      final r = await Process.run('reg', ['query', r'HKLM\HARDWARE\DEVICEMAP\SERIALCOMM']);
      if (r.exitCode != 0) return [];
      final out = <String>[];
      for (final line in (r.stdout as String).split('\n')) {
        final m = RegExp(r'REG_SZ\s+(COM\d+)').firstMatch(line);
        if (m != null) out.add(m.group(1)!);
      }
      out.sort((a, b) => int.parse(a.substring(3)).compareTo(int.parse(b.substring(3))));
      return out;
    } catch (_) {
      return [];
    }
  }

  /// Opens [name] ("COM5") as raw 8N1 at [baud]. Throws on failure.
  static Future<WinSerial> open(String name, int baud) async {
    final path = r'\\.\' + name;
    final p = path.toNativeUtf16();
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

    final flag = calloc<Uint8>(1);
    final s = WinSerial._(h, flag);
    final port = ReceivePort();
    port.listen((m) {
      if (m is TransferableTypedData) {
        if (!s._rx.isClosed) s._rx.add(m.materialize().asUint8List());
      } else {
        // reader ended (closed or unplugged): it already closed the handle
        port.close();
        calloc.free(flag);
        s._closed = true;
        if (!s._rx.isClosed) s._rx.close();
      }
    });
    await Isolate.spawn(_reader, [port.sendPort, h, flag.address]);
    return s;
  }

  /// Writes all of [data]; throws if the port is gone.
  void write(Uint8List data) {
    if (_closed || _stopFlag.value != 0) throw const OSError('port closed', 0);
    final buf = calloc<Uint8>(data.length);
    final n = calloc<Uint32>();
    try {
      buf.asTypedList(data.length).setAll(0, data);
      if (_writeFile(_handle, buf, data.length, n, nullptr) == 0) {
        throw const OSError('WriteFile failed', 0);
      }
    } finally {
      calloc.free(buf);
      calloc.free(n);
    }
  }

  /// Stops the reader; it closes the handle within ~50 ms.
  void close() {
    if (_closed) return;
    _stopFlag.value = 1;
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
      }
    }
    stop.value = 1;
    _closeHandle(h);
    calloc.free(buf);
    calloc.free(n);
    send.send(null);
  }
}
