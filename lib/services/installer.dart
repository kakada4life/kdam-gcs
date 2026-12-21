import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../version.dart';

/// Self-install for the desktop builds (Windows zip / Linux tarball).
///
/// Running the app once from an extracted folder can copy it to a fixed place
/// and add a Start-menu (Windows) or app-menu (Linux) entry, so it shows up in
/// the search bar from then on. The Windows installer (KDAM_GCS_Setup.exe)
/// installs to the same folder, so both ways end up the same.
class Installer {
  static bool get supported => Platform.isWindows || Platform.isLinux;

  static String get _exe => Platform.resolvedExecutable;
  static Directory get _exeDir => File(_exe).parent;

  // ── locations ──────────────────────────────────────────────
  static String get _home => Platform.environment['HOME'] ?? '';
  static String get _winLocal => Platform.environment['LOCALAPPDATA'] ?? '';
  static String get _winRoaming => Platform.environment['APPDATA'] ?? '';

  /// Where the app gets installed (per user, no admin rights needed).
  static String get installDir => Platform.isWindows
      ? '$_winLocal\\Programs\\KDAM GCS'
      : '$_home/.local/share/kdam-gcs';

  static String get _installedExe => Platform.isWindows
      ? '$installDir\\kdam_gcs.exe'
      : '$installDir/kdam_gcs';

  static String get _startMenuLink =>
      '$_winRoaming\\Microsoft\\Windows\\Start Menu\\Programs\\KDAM GCS.lnk';
  static String get _desktopLink {
    final profile = Platform.environment['USERPROFILE'] ?? '';
    return '$profile\\Desktop\\KDAM GCS.lnk';
  }

  static String get _linuxDesktopFile => '$_home/.local/share/applications/kdam-gcs.desktop';
  static const _uninstallKey =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\KDAM GCS';

  static bool _samePath(String a, String b) => Platform.isWindows
      ? a.toLowerCase().replaceAll('/', '\\') == b.toLowerCase().replaceAll('/', '\\')
      : a == b;

  /// This copy runs from the install folder.
  static bool get runningInstalled => _samePath(_exeDir.path, installDir);

  /// The app can be found in the Start menu / app menu.
  static bool get isInstalled {
    if (!supported) return true;
    if (Platform.isWindows) {
      // per-user (installer default / self-install) or all-users installer
      final common = Platform.environment['ProgramData'] ?? r'C:\ProgramData';
      return File(_startMenuLink).existsSync() ||
          File('$common\\Microsoft\\Windows\\Start Menu\\Programs\\KDAM GCS.lnk').existsSync();
    }
    return File(_linuxDesktopFile).existsSync();
  }

  /// Windows Explorer can "open" a zip and start the exe from a temp copy:
  /// the DLLs next to it are missing and nothing persists.
  static bool get runningFromTemp {
    final p = _exe.toLowerCase();
    final tmp = (Platform.environment['TEMP'] ?? '/tmp').toLowerCase();
    return tmp.isNotEmpty && p.startsWith(tmp);
  }

  // ── "don't ask again" ─────────────────────────────────────
  static Future<File> _flag() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/install_prompt_off');
  }

  /// Show the first-run "add to Start menu?" prompt.
  static Future<bool> shouldPrompt() async {
    if (!supported || isInstalled) return false;
    try {
      return !(await (await _flag()).exists());
    } catch (_) {
      return true;
    }
  }

  static Future<void> neverAsk() async {
    try {
      final f = await _flag();
      await f.parent.create(recursive: true);
      await f.writeAsString('1');
    } catch (_) {}
  }

  // ── install ───────────────────────────────────────────────
  /// Copies the app to [installDir] (unless it already runs from there) and
  /// adds the menu entry. Returns true if the installed copy should now be
  /// started instead of this one ([relaunchInstalled]).
  static Future<bool> install({bool desktopShortcut = false}) async {
    final base = Platform.isWindows ? _winLocal : _home;
    if (base.isEmpty) throw const OSError('no user folder (LOCALAPPDATA / HOME unset)', 0);
    final copied = !runningInstalled;
    if (copied) await _copyApp();
    if (Platform.isWindows) {
      await _winShortcut(_startMenuLink);
      if (desktopShortcut) await _winShortcut(_desktopLink);
      await _winRegisterUninstall();
    } else {
      await _linuxDesktopEntry();
    }
    return copied;
  }

  static Future<void> _copyApp() async {
    final dst = Directory(installDir);
    if (await dst.exists()) {
      // old version: replace it (fails if that copy is running)
      await dst.delete(recursive: true);
    }
    await _copyDir(_exeDir, dst);
    if (Platform.isLinux) {
      await Process.run('chmod', ['+x', _installedExe]);
    }
  }

  static Future<void> _copyDir(Directory src, Directory dst) async {
    await dst.create(recursive: true);
    await for (final e in src.list(followLinks: false)) {
      final name = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
      final target = '${dst.path}${Platform.pathSeparator}$name';
      if (e is Directory) {
        await _copyDir(e, Directory(target));
      } else if (e is File) {
        await e.copy(target);
      }
    }
  }

  /// Starts the installed copy (detached), so the caller can exit.
  static Future<void> relaunchInstalled() async {
    await Process.start(_installedExe, const [],
        workingDirectory: installDir, mode: ProcessStartMode.detached);
  }

  static String _ps(String s) => "'${s.replaceAll("'", "''")}'";

  static Future<void> _winShortcut(String lnk) async {
    final script = [
      r'$s=(New-Object -ComObject WScript.Shell).CreateShortcut(' + _ps(lnk) + ')',
      r'$s.TargetPath=' + _ps(_installedExe),
      r'$s.WorkingDirectory=' + _ps(installDir),
      r'$s.IconLocation=' + _ps('$_installedExe,0'),
      r"$s.Description='KDAM GCS ground control station'",
      r'$s.Save()',
    ].join(';');
    final r = await Process.run('powershell',
        ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', script]);
    if (r.exitCode != 0) throw OSError('shortcut: ${r.stderr}', r.exitCode);
  }

  static Future<void> _winRegisterUninstall() async {
    Future<void> add(String name, String value, [String type = 'REG_SZ']) =>
        Process.run('reg', ['add', _uninstallKey, '/v', name, '/t', type, '/d', value, '/f']);
    await add('DisplayName', 'KDAM GCS');
    await add('DisplayVersion', kAppVersion);
    await add('Publisher', 'kakada4life');
    await add('DisplayIcon', _installedExe);
    await add('InstallLocation', installDir);
    await add('UninstallString', '"$_installedExe" --uninstall');
    await add('NoModify', '1', 'REG_DWORD');
    await add('NoRepair', '1', 'REG_DWORD');
  }

  static Future<void> _linuxDesktopEntry() async {
    // icon: the logo shipped in the Flutter assets of the installed copy
    final icon = '$installDir/data/flutter_assets/assets/logo.png';
    final f = File(_linuxDesktopFile);
    await f.parent.create(recursive: true);
    await f.writeAsString('''[Desktop Entry]
Type=Application
Name=KDAM GCS
Comment=Ground control station for ArduPilot drones (USB / LoRa / WiFi)
Exec=$_installedExe
Icon=$icon
Terminal=false
Categories=Utility;Science;
StartupWMClass=kdam_gcs
''');
    await Process.run('update-desktop-database', ['$_home/.local/share/applications'])
        .catchError((_) => ProcessResult(0, 0, '', ''));
  }

  // ── uninstall (Windows "Apps & features" runs: kdam_gcs.exe --uninstall) ──
  /// Removes the menu entries and, if run from the install folder, deletes it
  /// after this process exits. The caller should exit right after.
  static Future<void> uninstall() async {
    if (Platform.isWindows) {
      for (final l in [_startMenuLink, _desktopLink]) {
        try {
          await File(l).delete();
        } catch (_) {}
      }
      await Process.run('reg', ['delete', _uninstallKey, '/f']);
      if (runningInstalled) {
        // wait for this exe to exit, then remove the folder
        await Process.start(
            'cmd',
            ['/c', 'ping 127.0.0.1 -n 3 >nul & rmdir /s /q "$installDir"'],
            mode: ProcessStartMode.detached);
      }
    } else if (Platform.isLinux) {
      try {
        await File(_linuxDesktopFile).delete();
      } catch (_) {}
      if (runningInstalled) {
        await Process.start('sh', ['-c', 'sleep 2; rm -rf "$installDir"'],
            mode: ProcessStartMode.detached);
      }
    }
  }
}
