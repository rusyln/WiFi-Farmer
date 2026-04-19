import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';

final Guid kServiceUuid = Guid('0000A00A-0000-1000-8000-00805F9B34FB');
final Guid kReadCharUuid = Guid('0000B001-0000-1000-8000-00805F9B34FB');
final Guid kWriteCharUuid = Guid('0000B002-0000-1000-8000-00805F9B34FB');
final Guid kNotifyCharUuid = Guid('0000B003-0000-1000-8000-00805F9B34FB');

void main() {
  runApp(const FarmerViewerApp());
}

class FarmerViewerApp extends StatelessWidget {
  const FarmerViewerApp({super.key});

  @override
  Widget build(BuildContext context) {
    const base = Color(0xFF050A05);
    const panel = Color(0xFF0A120A);
    const neon = Color(0xFF32FF6A);
    const neonSoft = Color(0xFF17C951);

    return MaterialApp(
      title: 'Farmer Viewer',
      theme: ThemeData(
        fontFamily: 'monospace',
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: base,
        colorScheme: const ColorScheme.dark(
          primary: neon,
          secondary: neonSoft,
          surface: panel,
          onPrimary: Color(0xFF001106),
          onSecondary: Color(0xFF001106),
          onSurface: Color(0xFFC6FFD6),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: Colors.transparent,
          foregroundColor: neon,
          elevation: 0,
          centerTitle: false,
          titleTextStyle: TextStyle(
            fontFamily: 'monospace',
            fontSize: 19,
            fontWeight: FontWeight.w700,
            color: neon,
            letterSpacing: 0.7,
          ),
        ),
      ),
      home: const ViewerScreen(),
    );
  }
}

class ViewerScreen extends StatefulWidget {
  const ViewerScreen({super.key});

  @override
  State<ViewerScreen> createState() => _ViewerScreenState();
}

class _ViewerScreenState extends State<ViewerScreen> {
  static const MethodChannel _fgServiceChannel =
      MethodChannel('com.farmer.viewer/foreground_service');

  final List<ScanResult> _scanResults = <ScanResult>[];

  BluetoothDevice? _device;
  BluetoothCharacteristic? _readChar;
  BluetoothCharacteristic? _writeChar;
  BluetoothCharacteristic? _notifyChar;

  StreamSubscription<List<ScanResult>>? _scanSub;
  StreamSubscription<List<int>>? _notifySub;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  StreamSubscription<Position>? _gpsSub;
  Timer? _autoRetryTimer;
  Future<void> _bleWriteQueue = Future<void>.value();

  String _connectionState = 'Disconnected';
  String _statusJson = 'No status yet';
  bool _isScanning = false;
  bool _gpsForwarding = false;
  bool _isConnecting = false;
  bool _manualDisconnect = false;
  String? _lastMasterId;
  _GpsInputMode _gpsInputMode = _GpsInputMode.auto;
  bool _masterSupportsGpsMode = false;
  DateTime? _lastGpsForwardTs;
  double? _lastGpsForwardLat;
  double? _lastGpsForwardLon;
  double? _smoothLat;
  double? _smoothLon;
  double? _smoothAccuracy;
  DateTime? _burstUntilUtc;
  double? _lastAcceptedHeadingDeg;
  DateTime? _lastSampleTs;
  double? _lastSampleLat;
  double? _lastSampleLon;
  double? _lastSampleCourseDeg;

  static const double _speedStationaryMaxMps = 0.8;
  static const double _speedWalkingMaxMps = 2.8;
  static const Duration _burstDuration = Duration(seconds: 8);
  static const double _turnTriggerDeg = 26.0;
  static const double _hardOutlierHeadingDeg = 95.0;

  bool get _mobilePlatform => !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  @override
  void initState() {
    super.initState();
    if (_mobilePlatform) {
      unawaited(_bootstrapAutoConnect());
    }
  }

  @override
  void dispose() {
    unawaited(_setForegroundService(active: false));
    _scanSub?.cancel();
    _notifySub?.cancel();
    _connSub?.cancel();
    _gpsSub?.cancel();
    _autoRetryTimer?.cancel();
    if (_device != null) {
      unawaited(_device!.disconnect());
    }
    super.dispose();
  }

  Future<void> _requestPermissions() async {
    final perms = <Permission>[
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.locationWhenInUse,
      Permission.notification,
    ];
    if (_mobilePlatform && Platform.isIOS) {
      perms.add(Permission.locationAlways);
    }
    await perms.request();
  }

  Future<void> _setForegroundService({
    required bool active,
    String? text,
  }) async {
    if (!_mobilePlatform || !Platform.isAndroid) return;
    try {
      if (active) {
        final payload = <String, dynamic>{
          'text': text ?? 'BLE monitor active',
        };
        await _fgServiceChannel.invokeMethod('startForegroundService', payload);
      } else {
        await _fgServiceChannel.invokeMethod('stopForegroundService');
      }
    } catch (_) {
      // Keep UI flow resilient even if foreground service bridge fails.
    }
  }

  bool _isMasterCandidate(ScanResult r) {
    final name = r.device.platformName;
    final advName = r.advertisementData.advName;
    return name.contains('FARMER_MASTER') ||
        name.contains('FARMER') ||
        advName.contains('FARMER_MASTER') ||
        advName.contains('FARMER') ||
        name.contains('RTK_BT_PERIPHERAL');
  }

  ScanResult? _bestMasterCandidate(List<ScanResult> results) {
    final candidates = results.where(_isMasterCandidate).toList();
    if (candidates.isEmpty) return null;
    if (_lastMasterId != null && _lastMasterId!.isNotEmpty) {
      for (final c in candidates) {
        if (c.device.remoteId.str == _lastMasterId) {
          return c;
        }
      }
    }
    candidates.sort((a, b) => b.rssi.compareTo(a.rssi));
    return candidates.first;
  }

  Future<void> _bootstrapAutoConnect() async {
    await _startScan(autoConnect: true);
    _autoRetryTimer = Timer.periodic(const Duration(seconds: 12), (_) {
      if (_device != null || _isScanning || _isConnecting) return;
      unawaited(_startScan(autoConnect: true));
    });
  }

  Future<void> _startScan({bool autoConnect = false}) async {
    await _requestPermissions();

    setState(() {
      _isScanning = true;
      _scanResults.clear();
    });

    await _scanSub?.cancel();
    _scanSub = FlutterBluePlus.scanResults.listen((results) {
      final filtered = results.where(_isMasterCandidate).toList();
      setState(() {
        _scanResults
          ..clear()
          ..addAll(filtered);
      });

      if (autoConnect && _device == null && !_isConnecting) {
        final candidate = _bestMasterCandidate(filtered);
        if (candidate != null) {
          unawaited(_connect(candidate));
        }
      }
    });

    await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));
    if (mounted) {
      setState(() => _isScanning = false);
    }
  }

  Future<void> _connect(ScanResult result) async {
    if (_isConnecting) return;
    await FlutterBluePlus.stopScan();
    setState(() {
      _isConnecting = true;
      _connectionState = 'Connecting...';
    });

    try {
      _device = result.device;
      _manualDisconnect = false;
      await _device!.connect(timeout: const Duration(seconds: 15));
      _lastMasterId = _device!.remoteId.str;
      await _connSub?.cancel();
      _connSub = _device!.connectionState.listen((state) {
        if (state == BluetoothConnectionState.disconnected) {
          unawaited(_handleLinkDrop());
        }
      });
      await _discoverGatt();

      if (mounted) {
        setState(() {
          _connectionState = 'Connected: ${_device!.platformName}';
        });
      }

      await _sendCommand('STATUS');
      await _setForegroundService(
        active: true,
        text: 'Connected to ${_device!.platformName}',
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _connectionState = 'Connect failed: $e';
          _device = null;
        });
      }
      await _setForegroundService(active: false);
    } finally {
      if (mounted) {
        setState(() => _isConnecting = false);
      } else {
        _isConnecting = false;
      }
    }
  }

  Future<void> _discoverGatt() async {
    if (_device == null) return;

    final services = await _device!.discoverServices();
    BluetoothCharacteristic? read;
    BluetoothCharacteristic? write;
    BluetoothCharacteristic? notify;

    for (final service in services) {
      if (service.uuid == kServiceUuid) {
        for (final c in service.characteristics) {
          if (c.uuid == kReadCharUuid) read = c;
          if (c.uuid == kWriteCharUuid) write = c;
          if (c.uuid == kNotifyCharUuid) notify = c;
        }
      }
    }

    _readChar = read;
    _writeChar = write;
    _notifyChar = notify;

    if (_notifyChar != null) {
      await _notifyChar!.setNotifyValue(true);
      await _notifySub?.cancel();
      _notifySub = _notifyChar!.onValueReceived.listen(_onNotify);
      await _notifyChar!.read();
    }

    if (_readChar != null) {
      final data = await _readChar!.read();
      _onNotify(data);
    }
  }

  void _onNotify(List<int> data) {
    final text = utf8.decode(data, allowMalformed: true).trim();
    if (text.isEmpty) return;

    String formatted = text;
    try {
      final obj = jsonDecode(text);
      formatted = const JsonEncoder.withIndent('  ').convert(obj);
      if (obj is Map<String, dynamic>) {
        final gps = obj['gps'];
        if (gps is Map<String, dynamic>) {
          final mode = gps['mode'];
          if (mode is String) {
            _masterSupportsGpsMode = true;
            _gpsInputMode = _gpsInputModeFromMaster(mode);
          }
        }
      }
    } catch (_) {
      // Keep original payload if master sends non-JSON line.
    }

    setState(() {
      _statusJson = formatted;
    });
  }

  Future<void> _sendCommand(String cmd, {bool allowLongWrite = false}) async {
    final writeChar = _writeChar;
    if (writeChar == null || _device == null) return;

    _bleWriteQueue = _bleWriteQueue.then((_) async {
      try {
        await writeChar.write(
          utf8.encode(cmd),
          withoutResponse: false,
          allowLongWrite: allowLongWrite,
        );
      } catch (e) {
        if (mounted) {
          setState(() {
            _connectionState = 'Write failed: $e';
          });
        } else {
          _connectionState = 'Write failed: $e';
        }
      }
    });

    await _bleWriteQueue;
  }

  Future<void> _refreshStatus() async {
    await _sendCommand('STATUS');
  }

  Future<void> _setGpsInputMode(_GpsInputMode mode) async {
    if (_device == null) return;
    final prev = _gpsInputMode;
    _gpsInputMode = mode;
    if (mounted) setState(() {});
    await _sendCommand('GPS_MODE,${_gpsInputModeToMaster(mode)}');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await _refreshStatus();
    await Future<void>.delayed(const Duration(milliseconds: 350));

    if (!_masterSupportsGpsMode) {
      _gpsInputMode = prev;
      if (mounted) {
        setState(() {
          _connectionState =
              'GPS_MODE not supported by current master firmware';
        });
      } else {
        _connectionState =
            'GPS_MODE not supported by current master firmware';
      }
      return;
    }

    if (_gpsInputMode != mode) {
      if (mounted) {
        setState(() {
          _connectionState =
              'GPS mode apply timeout (master did not confirm yet)';
        });
      } else {
        _connectionState =
            'GPS mode apply timeout (master did not confirm yet)';
      }
      return;
    }

    if (mounted) {
      setState(() {
        _connectionState = 'GPS mode set: ${_gpsInputModeToMaster(mode)}';
      });
    } else {
      _connectionState = 'GPS mode set: ${_gpsInputModeToMaster(mode)}';
    }
  }

  Future<void> _toggleGpsForwarding(bool enabled) async {
    if (enabled) {
      await _gpsSub?.cancel();
      _gpsSub = null;
      _lastGpsForwardTs = null;
      _lastGpsForwardLat = null;
      _lastGpsForwardLon = null;
      _smoothLat = null;
      _smoothLon = null;
      _smoothAccuracy = null;
      _burstUntilUtc = null;
      _lastAcceptedHeadingDeg = null;
      _lastSampleTs = null;
      _lastSampleLat = null;
      _lastSampleLon = null;
      _lastSampleCourseDeg = null;

      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) return;

      final perm = await Geolocator.requestPermission();
      if (perm == LocationPermission.denied ||
          perm == LocationPermission.deniedForever) {
        return;
      }

      final LocationSettings locationSettings;
      if (_mobilePlatform && Platform.isIOS) {
        locationSettings = const AppleSettings(
          accuracy: LocationAccuracy.best,
          distanceFilter: 1,
          pauseLocationUpdatesAutomatically: false,
          allowBackgroundLocationUpdates: true,
          showBackgroundLocationIndicator: true,
        );
      } else {
        locationSettings = const LocationSettings(
          accuracy: LocationAccuracy.best,
          distanceFilter: 1,
        );
      }

      _gpsSub =
          Geolocator.getPositionStream(
            locationSettings: locationSettings,
          ).listen(
            (position) async {
              if (!_gpsForwarding || _device == null) return;
              if (!_isUsableGps(position)) return;

              final now = DateTime.now().toUtc();
              final speedMps = _effectiveSpeedMps(position, now);
              final profile = _profileForSpeed(speedMps);
              if (!_passesHeadingOutlierGate(position, now, speedMps)) {
                _rememberSample(position, now);
                return;
              }
              _updateBurstState(position, now, speedMps);
              final burstActive =
                  _burstUntilUtc != null && now.isBefore(_burstUntilUtc!);
              if (!_shouldForwardNow(
                position,
                now,
                profile: profile,
                burstActive: burstActive,
              )) {
                _rememberSample(position, now);
                return;
              }

              final filtered = _smoothPosition(position);
              final fix = 1;
              final lat = _safeCoord(filtered.$1);
              final lon = _safeCoord(filtered.$2);
              final alt = _safeNumber(position.altitude);
              final speed = _safeNumber(speedMps);
              final heading = _safeNumber(position.heading);
              final cmd =
                  'GPS_SET,${now.toIso8601String()},$lat,$lon,$alt,$speed,$heading,$fix';

              _lastGpsForwardTs = now;
              _lastGpsForwardLat = filtered.$1;
              _lastGpsForwardLon = filtered.$2;
              if (_isHeadingUsable(position.heading)) {
                _lastAcceptedHeadingDeg = _normalizeDeg(position.heading);
              }
              _rememberSample(position, now);

              await _sendCommand(cmd, allowLongWrite: true);
            },
            onError: (e) {
              if (mounted) {
                setState(() {
                  _gpsForwarding = false;
                  _connectionState = 'GPS stream error: $e';
                });
              } else {
                _gpsForwarding = false;
                _connectionState = 'GPS stream error: $e';
              }
            },
          );
    } else {
      await _gpsSub?.cancel();
      _gpsSub = null;
    }

    setState(() => _gpsForwarding = enabled);
  }

  bool _isUsableGps(Position p) {
    if (!p.latitude.isFinite || !p.longitude.isFinite) return false;
    if (p.latitude.abs() < 0.000001 && p.longitude.abs() < 0.000001) {
      return false;
    }

    final acc = p.accuracy;
    if (!acc.isFinite || acc <= 0) return false;
    if (acc > 45) return false;

    final age = DateTime.now().toUtc().difference(p.timestamp.toUtc()).abs();
    if (age > const Duration(seconds: 8)) return false;

    return true;
  }

  bool _shouldForwardNow(
    Position p,
    DateTime nowUtc, {
    required _GpsMotionProfile profile,
    required bool burstActive,
  }) {
    final lastTs = _lastGpsForwardTs;
    final lastLat = _lastGpsForwardLat;
    final lastLon = _lastGpsForwardLon;

    if (lastTs == null || lastLat == null || lastLon == null) {
      return true;
    }

    final elapsed = nowUtc.difference(lastTs);
    final minInterval =
        burstActive ? const Duration(milliseconds: 900) : profile.minInterval;
    if (elapsed < minInterval) {
      return false;
    }

    final moved = Geolocator.distanceBetween(
      lastLat,
      lastLon,
      p.latitude,
      p.longitude,
    );
    final moveThreshold = burstActive
        ? (p.accuracy * 0.2).clamp(0.8, 2.5)
        : (profile.baseMoveThresholdM +
              (p.accuracy * profile.accuracyScale))
            .clamp(profile.minMoveThresholdM, profile.maxMoveThresholdM);

    if (moved >= moveThreshold) {
      return true;
    }
    if (elapsed >= profile.forceInterval) {
      return true;
    }
    if (burstActive && elapsed >= const Duration(seconds: 2)) {
      return true;
    }
    return false;
  }

  (double, double) _smoothPosition(Position p) {
    final speed = _effectiveSpeedMps(p, DateTime.now().toUtc());
    final profile = _profileForSpeed(speed);
    final acc = p.accuracy.clamp(1.0, 45.0);
    final normalized = 1.0 - ((acc - 1.0) / 44.0);
    final alpha =
        (profile.smoothingAlphaMin +
                (profile.smoothingAlphaMax - profile.smoothingAlphaMin) *
                    normalized)
            .clamp(profile.smoothingAlphaMin, profile.smoothingAlphaMax);

    if (_smoothLat == null || _smoothLon == null || _smoothAccuracy == null) {
      _smoothLat = p.latitude;
      _smoothLon = p.longitude;
      _smoothAccuracy = p.accuracy;
      return (_smoothLat!, _smoothLon!);
    }

    _smoothLat = (_smoothLat! * (1.0 - alpha)) + (p.latitude * alpha);
    _smoothLon = (_smoothLon! * (1.0 - alpha)) + (p.longitude * alpha);
    _smoothAccuracy = (_smoothAccuracy! * (1.0 - alpha)) + (p.accuracy * alpha);

    return (_smoothLat!, _smoothLon!);
  }

  double _effectiveSpeedMps(Position p, DateTime nowUtc) {
    if (p.speed.isFinite && p.speed >= 0) {
      return p.speed;
    }
    if (_lastSampleTs == null || _lastSampleLat == null || _lastSampleLon == null) {
      return 0;
    }
    final dt = nowUtc.difference(_lastSampleTs!).inMilliseconds / 1000.0;
    if (dt <= 0.2) return 0;
    final dist = Geolocator.distanceBetween(
      _lastSampleLat!,
      _lastSampleLon!,
      p.latitude,
      p.longitude,
    );
    return dist / dt;
  }

  _GpsMotionProfile _profileForSpeed(double speedMps) {
    if (speedMps <= _speedStationaryMaxMps) {
      return const _GpsMotionProfile(
        name: 'stationary',
        minInterval: Duration(seconds: 5),
        forceInterval: Duration(seconds: 10),
        baseMoveThresholdM: 1.0,
        accuracyScale: 0.12,
        minMoveThresholdM: 1.0,
        maxMoveThresholdM: 4.0,
        smoothingAlphaMin: 0.14,
        smoothingAlphaMax: 0.45,
      );
    }
    if (speedMps <= _speedWalkingMaxMps) {
      return const _GpsMotionProfile(
        name: 'walking',
        minInterval: Duration(seconds: 2),
        forceInterval: Duration(seconds: 6),
        baseMoveThresholdM: 1.8,
        accuracyScale: 0.18,
        minMoveThresholdM: 1.5,
        maxMoveThresholdM: 6.0,
        smoothingAlphaMin: 0.22,
        smoothingAlphaMax: 0.62,
      );
    }
    return const _GpsMotionProfile(
      name: 'vehicle',
      minInterval: Duration(seconds: 1),
      forceInterval: Duration(seconds: 3),
      baseMoveThresholdM: 3.0,
      accuracyScale: 0.22,
      minMoveThresholdM: 2.0,
      maxMoveThresholdM: 12.0,
      smoothingAlphaMin: 0.35,
      smoothingAlphaMax: 0.82,
    );
  }

  bool _passesHeadingOutlierGate(Position p, DateTime nowUtc, double speedMps) {
    final lastLat = _lastGpsForwardLat;
    final lastLon = _lastGpsForwardLon;
    final lastTs = _lastGpsForwardTs;
    if (lastLat == null || lastLon == null || lastTs == null) return true;

    final dist = Geolocator.distanceBetween(lastLat, lastLon, p.latitude, p.longitude);
    final dt = nowUtc.difference(lastTs).inMilliseconds / 1000.0;
    if (dt <= 0.15) return false;

    final impliedSpeed = dist / dt;
    final maxLikelySpeed = math.max(16.0, speedMps * 3.0 + 6.0);
    if (impliedSpeed > maxLikelySpeed && dist > 30.0) {
      return false;
    }

    if (dist < 2.0 || speedMps < 1.2) {
      return true;
    }

    final courseDeg = _bearingDeg(lastLat, lastLon, p.latitude, p.longitude);
    if (_isHeadingUsable(p.heading)) {
      final headingDeg = _normalizeDeg(p.heading);
      final courseDelta = _angleDiffDeg(headingDeg, courseDeg).abs();
      if (courseDelta > _hardOutlierHeadingDeg) {
        return false;
      }
      if (_lastAcceptedHeadingDeg != null) {
        final drift = _angleDiffDeg(headingDeg, _lastAcceptedHeadingDeg!).abs();
        if (drift > 120.0 && dist > 6.0) {
          return false;
        }
      }
    }

    return true;
  }

  void _updateBurstState(Position p, DateTime nowUtc, double speedMps) {
    if (speedMps < 0.9) return;

    bool trigger = false;
    final headingValid = _isHeadingUsable(p.heading);
    final currentHeading = headingValid ? _normalizeDeg(p.heading) : null;
    if (currentHeading != null && _lastAcceptedHeadingDeg != null) {
      final delta = _angleDiffDeg(currentHeading, _lastAcceptedHeadingDeg!).abs();
      if (delta >= _turnTriggerDeg) {
        trigger = true;
      }
    }

    final lastLat = _lastGpsForwardLat;
    final lastLon = _lastGpsForwardLon;
    if (!trigger && lastLat != null && lastLon != null) {
      final moved = Geolocator.distanceBetween(lastLat, lastLon, p.latitude, p.longitude);
      if (moved > 3.0) {
        final courseNow = _bearingDeg(lastLat, lastLon, p.latitude, p.longitude);
        if (_lastSampleCourseDeg != null) {
          final courseDelta = _angleDiffDeg(courseNow, _lastSampleCourseDeg!).abs();
          if (courseDelta >= (_turnTriggerDeg - 4.0)) {
            trigger = true;
          }
        }
      }
    }

    if (trigger) {
      _burstUntilUtc = nowUtc.add(_burstDuration);
    } else if (_burstUntilUtc != null && !nowUtc.isBefore(_burstUntilUtc!)) {
      _burstUntilUtc = null;
    }
  }

  void _rememberSample(Position p, DateTime nowUtc) {
    if (_lastSampleLat != null && _lastSampleLon != null) {
      final moved = Geolocator.distanceBetween(
        _lastSampleLat!,
        _lastSampleLon!,
        p.latitude,
        p.longitude,
      );
      if (moved >= 1.5) {
        _lastSampleCourseDeg = _bearingDeg(
          _lastSampleLat!,
          _lastSampleLon!,
          p.latitude,
          p.longitude,
        );
      }
    }
    _lastSampleTs = nowUtc;
    _lastSampleLat = p.latitude;
    _lastSampleLon = p.longitude;
  }

  bool _isHeadingUsable(double heading) {
    return heading.isFinite && heading >= 0 && heading <= 360;
  }

  double _normalizeDeg(double deg) {
    var v = deg % 360.0;
    if (v < 0) v += 360.0;
    return v;
  }

  double _angleDiffDeg(double a, double b) {
    var d = _normalizeDeg(a) - _normalizeDeg(b);
    if (d > 180) d -= 360;
    if (d < -180) d += 360;
    return d;
  }

  double _bearingDeg(double lat1, double lon1, double lat2, double lon2) {
    final p1 = lat1 * (math.pi / 180.0);
    final p2 = lat2 * (math.pi / 180.0);
    final dLon = (lon2 - lon1) * (math.pi / 180.0);
    final y = math.sin(dLon) * math.cos(p2);
    final x = math.cos(p1) * math.sin(p2) -
        math.sin(p1) * math.cos(p2) * math.cos(dLon);
    return _normalizeDeg(math.atan2(y, x) * (180.0 / math.pi));
  }

  String _safeCoord(double value) {
    if (!value.isFinite) return '0.0';
    return value.toStringAsFixed(7);
  }

  String _safeNumber(double value) {
    if (!value.isFinite) return '0';
    return value.toStringAsFixed(2);
  }

  String _gpsInputModeToMaster(_GpsInputMode mode) {
    switch (mode) {
      case _GpsInputMode.phoneOnly:
        return 'PHONE_ONLY';
      case _GpsInputMode.atgmOnly:
        return 'ATGM_ONLY';
      case _GpsInputMode.auto:
        return 'AUTO';
    }
  }

  _GpsInputMode _gpsInputModeFromMaster(String mode) {
    switch (mode.trim().toUpperCase()) {
      case 'PHONE_ONLY':
      case 'PHONE':
        return _GpsInputMode.phoneOnly;
      case 'ATGM_ONLY':
      case 'ATGM':
        return _GpsInputMode.atgmOnly;
      default:
        return _GpsInputMode.auto;
    }
  }

  Future<void> _disconnect() async {
    _manualDisconnect = true;
    await _setForegroundService(active: false);
    await _gpsSub?.cancel();
    await _notifySub?.cancel();
    await _connSub?.cancel();
    _connSub = null;
    if (_device != null) {
      await _device!.disconnect();
    }

    setState(() {
      _gpsForwarding = false;
      _connectionState = 'Disconnected';
      _device = null;
      _readChar = null;
      _writeChar = null;
      _notifyChar = null;
    });
  }

  Future<void> _handleLinkDrop() async {
    if (_manualDisconnect) {
      _manualDisconnect = false;
      return;
    }
    await _setForegroundService(active: false);
    await _gpsSub?.cancel();
    await _notifySub?.cancel();
    await _connSub?.cancel();
    _connSub = null;
    if (mounted) {
      setState(() {
        _gpsForwarding = false;
        _connectionState = 'Disconnected (auto-retry)';
        _device = null;
        _readChar = null;
        _writeChar = null;
        _notifyChar = null;
      });
    } else {
      _gpsForwarding = false;
      _connectionState = 'Disconnected (auto-retry)';
      _device = null;
      _readChar = null;
      _writeChar = null;
      _notifyChar = null;
    }
    if (!_isScanning && !_isConnecting) {
      await _startScan(autoConnect: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final connected = _device != null;
    final hasDevices = _scanResults.isNotEmpty;
    const neon = Color(0xFF32FF6A);
    const neonSoft = Color(0xFF17C951);
    const panel = Color(0xCC0A120A);
    const panelDeep = Color(0xDD060C06);

    final buttonStyle = OutlinedButton.styleFrom(
      foregroundColor: neon,
      side: const BorderSide(color: neonSoft, width: 1),
      textStyle: const TextStyle(
        fontFamily: 'monospace',
        fontWeight: FontWeight.w700,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    );

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: const Text('FARMER::CONSOLE'),
        actions: [
          IconButton(
            tooltip: 'Scan',
            icon: const Icon(Icons.radar, color: neon),
            onPressed: _isScanning ? null : _startScan,
          ),
          IconButton(
            tooltip: 'Refresh status',
            icon: const Icon(Icons.sync, color: neon),
            onPressed: connected ? _refreshStatus : null,
          ),
        ],
      ),
      body: Stack(
        children: [
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color(0xFF020502),
                  Color(0xFF071107),
                  Color(0xFF020502),
                ],
              ),
            ),
            child: SizedBox.expand(),
          ),
          IgnorePointer(
            child: CustomPaint(
              painter: _ScanlinePainter(),
              child: const SizedBox.expand(),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  decoration: BoxDecoration(
                    color: panel,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: neonSoft.withValues(alpha: 0.7)),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x5517C951),
                        blurRadius: 12,
                        spreadRadius: 1,
                      ),
                    ],
                  ),
                  padding: const EdgeInsets.all(14),
                  child: Row(
                    children: [
                      Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          color: connected
                              ? const Color(0x2217C951)
                              : const Color(0x22FF4D4D),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: connected ? neon : const Color(0xFFFF4D4D),
                          ),
                        ),
                        child: Icon(
                          connected ? Icons.link : Icons.link_off,
                          color: connected ? neon : const Color(0xFFFF4D4D),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              connected ? 'LINK ESTABLISHED' : 'LINK DOWN',
                              style: theme.textTheme.titleMedium?.copyWith(
                                color: connected ? neon : const Color(0xFFFF7A7A),
                                fontWeight: FontWeight.w800,
                                letterSpacing: 1.0,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _connectionState,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: const Color(0xFF9DEFB5),
                                fontSize: 12.5,
                                letterSpacing: 0.2,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (_isScanning)
                        const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.2,
                            color: neon,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Container(
                  decoration: BoxDecoration(
                    color: panelDeep,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: neonSoft.withValues(alpha: 0.45)),
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'PHONE GPS FORWARDER',
                              style: theme.textTheme.labelLarge?.copyWith(
                                color: neon,
                                letterSpacing: 0.9,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 2),
                            const Text(
                              'Stream GPS_SET packets to master',
                              style: TextStyle(
                                color: Color(0xFF7BD093),
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Switch(
                        value: _gpsForwarding,
                        activeThumbColor: neon,
                        activeTrackColor: const Color(0x6617C951),
                        onChanged: connected ? _toggleGpsForwarding : null,
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        style: buttonStyle,
                        onPressed: connected ? _disconnect : null,
                        icon: const Icon(Icons.power_settings_new, size: 18),
                        label: const Text('Disconnect'),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Container(
                  decoration: BoxDecoration(
                    color: panelDeep,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: neonSoft.withValues(alpha: 0.45)),
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'GPS SOURCE MODE',
                              style: theme.textTheme.labelLarge?.copyWith(
                                color: neon,
                                letterSpacing: 0.9,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 2),
                            const Text(
                              'AUTO / PHONE_ONLY / ATGM_ONLY',
                              style: TextStyle(
                                color: Color(0xFF7BD093),
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      SegmentedButton<_GpsInputMode>(
                        showSelectedIcon: false,
                        style: ButtonStyle(
                          foregroundColor: WidgetStateProperty.resolveWith<Color>(
                            (states) => states.contains(WidgetState.selected)
                                ? const Color(0xFF001106)
                                : neon,
                          ),
                          backgroundColor: WidgetStateProperty.resolveWith<Color>(
                            (states) => states.contains(WidgetState.selected)
                                ? neon
                                : Colors.transparent,
                          ),
                          side: WidgetStateProperty.all(
                            const BorderSide(color: neonSoft, width: 1),
                          ),
                          textStyle: WidgetStateProperty.all(
                            const TextStyle(fontFamily: 'monospace', fontSize: 12),
                          ),
                        ),
                        segments: const [
                          ButtonSegment(
                            value: _GpsInputMode.auto,
                            label: Text('AUTO'),
                          ),
                          ButtonSegment(
                            value: _GpsInputMode.phoneOnly,
                            label: Text('PHONE'),
                          ),
                          ButtonSegment(
                            value: _GpsInputMode.atgmOnly,
                            label: Text('ATGM'),
                          ),
                        ],
                        selected: {_gpsInputMode},
                        onSelectionChanged: connected
                            ? (sel) {
                                if (sel.isEmpty) return;
                                unawaited(_setGpsInputMode(sel.first));
                              }
                            : null,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Text(
                      'LIVE TELEMETRY',
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: neon,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.8,
                      ),
                    ),
                    const SizedBox(width: 10),
                    OutlinedButton.icon(
                      style: buttonStyle,
                      onPressed: connected ? _refreshStatus : null,
                      icon: const Icon(Icons.sync, size: 18),
                      label: const Text('Pull'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Expanded(
                  child: Container(
                    decoration: BoxDecoration(
                      color: const Color(0xE6030803),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: neonSoft.withValues(alpha: 0.55)),
                    ),
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(12),
                      child: SelectableText(
                        _statusJson,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          color: Color(0xFFB6FFC9),
                          height: 1.35,
                          fontSize: 12.4,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Text(
                      'TARGET NODES',
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: neon,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.8,
                      ),
                    ),
                    const Spacer(),
                    OutlinedButton.icon(
                      style: buttonStyle,
                      onPressed: _isScanning ? null : _startScan,
                      icon: const Icon(Icons.radar, size: 18),
                      label: const Text('Scan'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 180,
                  child: Container(
                    decoration: BoxDecoration(
                      color: panelDeep,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: neonSoft.withValues(alpha: 0.45)),
                    ),
                    child: hasDevices
                        ? ListView.builder(
                            padding: const EdgeInsets.symmetric(vertical: 6),
                            itemCount: _scanResults.length,
                            itemBuilder: (context, index) {
                              final r = _scanResults[index];
                              final name = r.device.platformName.isEmpty
                                  ? '(unnamed device)'
                                  : r.device.platformName;
                              return ListTile(
                                dense: true,
                                leading: const Icon(
                                  Icons.memory,
                                  color: neon,
                                  size: 20,
                                ),
                                title: Text(
                                  name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Color(0xFFC2FFD2),
                                    fontSize: 13.2,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                subtitle: Text(
                                  '${r.device.remoteId} | RSSI ${r.rssi}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Color(0xFF7BCF92),
                                    fontSize: 11.8,
                                  ),
                                ),
                                trailing: OutlinedButton(
                                  style: buttonStyle,
                                  onPressed: () => _connect(r),
                                  child: const Text('Connect'),
                                ),
                              );
                            },
                          )
                        : Center(
                            child: Padding(
                              padding: const EdgeInsets.all(12),
                              child: Text(
                                _isScanning
                                    ? 'Scanning for FARMER_MASTER...'
                                    : 'No devices detected. Press Scan.',
                                style: const TextStyle(
                                  color: Color(0xFF8DE4A6),
                                  fontFamily: 'monospace',
                                ),
                              ),
                            ),
                          ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

enum _GpsInputMode { auto, phoneOnly, atgmOnly }

class _GpsMotionProfile {
  final String name;
  final Duration minInterval;
  final Duration forceInterval;
  final double baseMoveThresholdM;
  final double accuracyScale;
  final double minMoveThresholdM;
  final double maxMoveThresholdM;
  final double smoothingAlphaMin;
  final double smoothingAlphaMax;

  const _GpsMotionProfile({
    required this.name,
    required this.minInterval,
    required this.forceInterval,
    required this.baseMoveThresholdM,
    required this.accuracyScale,
    required this.minMoveThresholdM,
    required this.maxMoveThresholdM,
    required this.smoothingAlphaMin,
    required this.smoothingAlphaMax,
  });
}

class _ScanlinePainter extends CustomPainter {
  const _ScanlinePainter();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = const Color(0x112BFF66);
    const gap = 4.0;
    for (double y = 0; y < size.height; y += gap) {
      canvas.drawRect(Rect.fromLTWH(0, y, size.width, 1), paint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
