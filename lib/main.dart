import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'dart:io';
import 'screens/home_page.dart';
import 'services/installer.dart';

Future<void> main(List<String> args) async {
  // "Apps & features" > Uninstall runs: kdam_gcs.exe --uninstall
  if (args.contains('--uninstall')) {
    await Installer.uninstall();
    exit(0);
  }
  WidgetsFlutterBinding.ensureInitialized();
  // Flight screen is designed for landscape, like commercial drone apps.
  SystemChrome.setPreferredOrientations([
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);
  runApp(const KdamGcsApp());
}

class KdamGcsApp extends StatelessWidget {
  const KdamGcsApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'KDAM GCS',
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF080C14),
      ),
      home: const HomePage(),
    );
  }
}