import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chappy_player/core/local_app_server.dart';
import 'package:chappy_player/core/log_store.dart';
import 'package:chappy_player/core/media_permission_policy.dart';
import 'package:chappy_player/core/miniapp_handoff_policy.dart';
import 'package:chappy_player/core/miniapp_game_network.dart';
import 'package:chappy_player/core/package_model.dart';
import 'package:chappy_player/core/package_repository.dart';
import 'package:chappy_player/core/storage_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';

class AppRunnerPage extends StatefulWidget {
  final ChappyPackage app;
  final PackageRepository repository;
  final LogStore logs;
  final bool openRecorderSettings;
  final bool openRecorderScreenOffOption;

  const AppRunnerPage({
    super.key,
    required this.app,
    required this.repository,
    required this.logs,
    this.openRecorderSettings = false,
    this.openRecorderScreenOffOption = false,
  });

  @override
  State<AppRunnerPage> createState() => _AppRunnerPageState();
}

class _AppRunnerPageState extends State<AppRunnerPage> with WidgetsBindingObserver {
  static const MethodChannel _mediaChannel =
      MethodChannel('dev.chappy.player/media_permissions');
  static const MethodChannel _handoffChannel =
      MethodChannel('dev.chappy.player/text_handoff');
  bool _handoffPending = false;
  bool _recorderSettingsOpened = false;
  bool _mediaPermissionPending = false;
  bool _nativeCapabilityPromptPending = false;
  final Set<String> _approvedNativeCapabilities = <String>{};
  final Set<String> _approvedGameOrigins = <String>{};
  bool _gameOriginPromptPending = false;
  int _gameConnectEpoch = 0;
  final MiniAppGameNetwork _gameNetwork = MiniAppGameNetwork();
  final Stopwatch _nativeApiClock = Stopwatch()..start();
  int _lastMotionSampleAt = -1000;
  bool _nativeMicPending = false;
  bool _nativeMicActive = false;
  bool _videoStartPending = false;
  bool _nativeVideoActive = false;
  bool _screenOffVideo = false; // Explicit camera FGS session only.
  bool _videoDark = false;
  double _darkHorizontalDrag = 0;

  // Armed only after the user explicitly enters dark recording mode.
  bool _darkSessionArmed = false;
  bool _volumeStartPending = false;
  bool _volumeStopPending = false;
  bool _darkPollBusy = false;
  Map<String, dynamic>? _lastVideoOptions;
  Timer? _darkVideoPollTimer;
  LocalAppServer? _server;
  WebViewController? _controller;
  String? _fatal;
  bool _loading = true;
  Timer? _loadWatchdog;
  int _loadProgress = 0;
  late final StorageService _storage = StorageService(widget.repository.dataRoot);
  late final Stopwatch _startTime;

  Future<void> _showScreenOffOption(WebViewController controller) async {
    try {
      // Scroll to the clearly labeled existing control; never activate it.
      await controller.runJavaScript(
          '(function(){var b=document.getElementById("recordScreenOff");'
          'if(b)b.scrollIntoView({block:"center"});})();');
    } catch (_) {}
  }

  Future<void> _showRecorderSettings(WebViewController controller) async {
    try {
      await controller.runJavaScript(
          '(function(){var b=document.getElementById("toggleSmartSettings");'
          'var p=document.getElementById("smartSettingsPanel");'
          'if(b&&p){if(p.hidden)b.click();b.scrollIntoView({block:"start"});}})();');
    } catch (_) {
      // Older Recorder packages can still expose their existing settings manually.
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startTime = Stopwatch()..start();
    _mediaChannel.setMethodCallHandler(_handleNativeVideoShortcut);
    unawaited(_initialize());
  }

  // OS volume buttons are intercepted by MainActivity only when dark mode is
  // active in the foreground. The first consent covers only this active dark session.
  Future<dynamic> _handleNativeVideoShortcut(MethodCall call) async {
    if (call.method != 'videoVolumeShortcut' || !_videoDark ||
        !_darkSessionArmed || !mounted ||
        ModalRoute.of(context)?.isCurrent != true) { return null; }
    if (call.arguments == 'stop' && _nativeVideoActive &&
        !_volumeStopPending && !_videoStartPending) {
      _volumeStopPending = true;
      try {
        await _stopNativeVideo();
      } catch (error) {
        unawaited(widget.logs.add(widget.app.id, 'error', 'volume-video-stop',
            'Video stop failed: $error'));
      } finally {
        _volumeStopPending = false;
      }
    } else if (call.arguments == 'start' && !_nativeVideoActive &&
        !_volumeStartPending && !_videoStartPending &&
        _lastVideoOptions != null) {
      _volumeStartPending = true;
      try {
        // Reuse the explicit consent from this STILL-FOREGROUND dark session.
        // Never expose the UI or open a fresh host dialog for volume-up.
        await _startNativeVideo(Map<String, dynamic>.from(_lastVideoOptions!),
            reuseDarkSessionConsent: true);
        try {
          await _controller?.runJavaScript(
              'window.dispatchEvent(new Event("chappy-native-video-started"));');
        } catch (_) {}
      } catch (error) {
        unawaited(widget.logs.add(widget.app.id, 'warning', 'volume-video-start',
            'Video restart cancelled or failed: $error'));
      } finally {
        _volumeStartPending = false;
      }
    }
    return null;
  }

  /// Each WebView request requires a manifest declaration, explicit in-app
  /// confirmation, and Android runtime permission. No silent auto-grants.
  Future<void> _handleMediaPermission(WebViewPermissionRequest request) async {
    final requested = <String>[];
    for (final type in request.types) {
      if (type == WebViewPermissionResourceType.camera) {
        requested.add('camera');
      } else if (type == WebViewPermissionResourceType.microphone) {
        requested.add('microphone');
      } else {
        await _denyMedia(request, 'unsupported WebView resource');
        return;
      }
    }
    if (!mounted || _mediaPermissionPending || _nativeVideoActive ||
        _videoStartPending ||
        ModalRoute.of(context)?.isCurrent != true ||
        !canRequestChappyMedia(widget.app.permissions, requested)) {
      await _denyMedia(request, 'not declared, no foreground route, or busy');
      return;
    }
    _mediaPermissionPending = true;
    final names = requested.map((e) => e == 'camera' ? 'カメラ' : 'マイク').join('・');
    try {
      unawaited(widget.logs.add(widget.app.id, 'info', 'media-permission',
          'Requested $requested'));
      final approved = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) => AlertDialog(
          title: Text('$names の使用許可'),
          content: Text('ミニアプリ「${widget.app.name}」が $names を使おうとしています。'
              '使用中の映像・音声はこのミニアプリ内で処理されます。'
              '信頼できるアプリにだけ許可してください。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false),
                child: const Text('拒否')),
            FilledButton(onPressed: () => Navigator.pop(dialog, true),
                child: const Text('今回だけ許可')),
          ],
        ),
      );
      if (approved != true || !mounted ||
          ModalRoute.of(context)?.isCurrent != true) {
        await _denyMedia(request, 'user denied or page closed');
        return;
      }
      final osGranted = await _mediaChannel.invokeMethod<bool>(
        'requestMediaPermissions', {'types': requested},
      );
      if (osGranted != true || !mounted ||
          ModalRoute.of(context)?.isCurrent != true) {
        await _denyMedia(request, 'Android denied or page closed');
        return;
      }
      await request.grant();
      await widget.logs.add(widget.app.id, 'info', 'media-permission',
          'Granted $requested for this WebView request');
    } catch (error) {
      await _denyMedia(request, 'permission request failed: $error');
    } finally {
      _mediaPermissionPending = false;
    }
  }

  Future<void> _denyMedia(WebViewPermissionRequest request, String reason) async {
    try {
      await request.deny();
    } catch (_) {
      // Android WebView may have already cancelled a pending request.
    }
    await widget.logs.add(widget.app.id, 'warning', 'media-permission',
        'Denied: $reason');
  }

  /// Native capture is stopped even when a mini-app JS handler is suspended.
  /// A second Android-side onPause guard exists in MainActivity.
  Future<void> _stopMedia() async {
    _darkVideoPollTimer?.cancel();
    _darkVideoPollTimer = null;
    _darkSessionArmed = false;
    _approvedNativeCapabilities.clear();
    _approvedGameOrigins.clear();
    ++_gameConnectEpoch; // Cancel a pending WSS consent as we leave foreground.
    _gameNetwork.pause();
    _lastVideoOptions = null;
    _nativeMicActive = false;
    // Only an explicit, user-consented foreground service may survive pause.
    final keepRecording = _screenOffVideo;
    _nativeVideoActive = keepRecording;
    if (_videoDark && mounted) {
      setState(() => _videoDark = false);
    } else {
      _videoDark = false;
    }
    try {
      await _mediaChannel.invokeMethod<bool>('stopNativeMic');
      if (!keepRecording) {
        await _mediaChannel.invokeMethod<dynamic>('stopNativeVideo');
      }
      await _mediaChannel.invokeMethod<bool>(
          'setVideoDark', {'enabled': false});
    } catch (_) {
      // Native host may already have gone away. Android onPause also stops.
    }
    // Never leave immersive bars hidden if the mini-app exits or backgrounds.
    try {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    } catch (_) {}
    final controller = _controller;
    if (controller == null) return;
    try {
      await controller.runJavaScript(
          'if (typeof window.__chappyStopMedia === "function") '
          'window.__chappyStopMedia();');
    } catch (_) {
      // WebView may already be disposed.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _gameNetwork.resume();
      if (_screenOffVideo) {
        unawaited(_nativeVideoStatus().catchError((Object _) => <String, dynamic>{}));
      }
    } else {
      unawaited(_stopMedia());
    }
  }

  /// Native AudioRecord is available only to a foreground mini-app that
  /// declares microphone permission, after user and Android consent.
  Future<Map<String, dynamic>> _startNativeMic() async {
    if (!mounted || _nativeMicPending || _nativeMicActive ||
        _nativeVideoActive || _videoStartPending ||
        ModalRoute.of(context)?.isCurrent != true ||
        !canRequestChappyMedia(widget.app.permissions, ['microphone'])) {
      throw StateError('Native microphone not permitted or already active');
    }
    _nativeMicPending = true;
    try {
      final approved = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) => AlertDialog(
          title: const Text('ネイティブマイクの使用許可'),
          content: Text('ミニアプリ「${widget.app.name}」がAndroidのマイクを直接使用して、'
              '音量と波形を表示しようとしています。音声は保存・送信しません。'
              'アプリを離れると録音を停止します。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false),
                child: const Text('拒否')),
            FilledButton(onPressed: () => Navigator.pop(dialog, true),
                child: const Text('今回だけ許可')),
          ],
        ),
      );
      if (approved != true || !mounted ||
          ModalRoute.of(context)?.isCurrent != true) {
        throw StateError('Native microphone request cancelled');
      }
      final osGranted = await _mediaChannel.invokeMethod<bool>(
        'requestMediaPermissions', {'types': ['microphone']},
      );
      if (osGranted != true || !mounted ||
          ModalRoute.of(context)?.isCurrent != true) {
        throw StateError('Android microphone permission unavailable');
      }
      final result = await _mediaChannel.invokeMapMethod<String, dynamic>(
          'startNativeMic');
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) {
        await _mediaChannel.invokeMethod<bool>('stopNativeMic');
        throw StateError('Native microphone page no longer foreground');
      }
      if (result == null || result['running'] != true) {
        throw StateError('Native microphone could not start');
      }
      _nativeMicActive = true;
      unawaited(widget.logs.add(widget.app.id, 'info', 'native-microphone',
          'Android AudioRecord started (waveform envelope only)'));
      return Map<String, dynamic>.from(result);
    } finally {
      _nativeMicPending = false;
    }
  }

  Future<Map<String, dynamic>> _nativeMicLevels() async {
    if (!_nativeMicActive || !mounted ||
        ModalRoute.of(context)?.isCurrent != true) {
      return {'running': false, 'rms': 0.0, 'levels': <double>[]};
    }
    final levels = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'readNativeMic');
    if (levels == null || levels['running'] != true) {
      _nativeMicActive = false;
      return {'running': false, 'rms': 0.0, 'levels': <double>[]};
    }
    return Map<String, dynamic>.from(levels);
  }

  Future<bool> _stopNativeMic() async {
    final wasActive = _nativeMicActive;
    _nativeMicActive = false;
    try {
      await _mediaChannel.invokeMethod<bool>('stopNativeMic');
    } finally {
      if (wasActive) {
        unawaited(widget.logs.add(widget.app.id, 'info',
            'native-microphone', 'Android AudioRecord stopped'));
      }
    }
    return true;
  }

  /// The initial capture requires a user-facing confirmation. Only foreground
  /// hardware volume-up from the already approved dark session can reuse it,
  /// with the exact same camera/audio/storage options and Android permissions.
  Future<Map<String, dynamic>> _startNativeVideo(
      Map<String, dynamic> options, {bool reuseDarkSessionConsent = false}) async {
    final audio = options['audio'] == true;
    final screenOff = options['screenOff'] == true;
    if (options['screenOff'] != null && options['screenOff'] is! bool) {
      throw const FormatException('Invalid screen-off recording option');
    }
    final needed = <String>[
      'camera', if (audio) 'microphone', if (screenOff) 'notifications'
    ];
    if (!mounted || _videoStartPending || _nativeVideoActive ||
        _nativeMicPending ||
        ModalRoute.of(context)?.isCurrent != true ||
        !canRequestChappyMedia(widget.app.permissions,
            ['camera', if (audio) 'microphone'])) {
      throw StateError('Video camera not permitted or already recording');
    }
    final lens = options['lens'];
    final quality = options['quality'];
    final storage = options['storage'];
    final rawMotion = options['motion'];
    if (rawMotion != null && rawMotion is! Map) {
      throw const FormatException('Invalid motion recording options');
    }
    final motion = rawMotion == null
        ? null : Map<String, dynamic>.from(rawMotion);
    final motionMode = motion?['mode'] ?? 'normal';
    final motionIdleSeconds = motion?['idleSeconds'] ?? 60;
    final motionSensitivity = motion?['sensitivity'] ?? 40;
    if (!{'normal', 'pause', 'stop'}.contains(motionMode) ||
        motionIdleSeconds is! int || motionIdleSeconds < 5 ||
        motionIdleSeconds > 300 ||
        motionSensitivity is! int || motionSensitivity < 0 ||
        motionSensitivity > 100) {
      throw const FormatException('Unsupported motion recording options');
    }
    if ((lens != 'back' && lens != 'front') ||
        (quality != '720' && quality != '1080') ||
        (storage != 'private' && storage != 'gallery')) {
      throw const FormatException('Invalid native video recording options');
    }
    final previous = _lastVideoOptions;
    final previousMotion = previous?['motion'];
    final sameMotion = (previousMotion == null && motion == null) ||
        (previousMotion is Map && motion != null &&
         previousMotion['mode'] == motionMode &&
         previousMotion['idleSeconds'] == motionIdleSeconds &&
         previousMotion['sensitivity'] == motionSensitivity);
    final canReuseDarkConsent = reuseDarkSessionConsent && !screenOff &&
        _darkSessionArmed && _videoDark && previous != null &&
        previous['lens'] == lens && previous['quality'] == quality &&
        previous['storage'] == storage && previous['audio'] == audio &&
        sameMotion;
    if (reuseDarkSessionConsent && !canReuseDarkConsent) {
      throw StateError('Dark camera session approval expired or settings changed');
    }
    _videoStartPending = true;
    try {
      if (!canReuseDarkConsent) {
        // Only the dedicated Recorder may opt out, using a preference owned
        // by the native host (not a mini-app-provided start option).
        final askEveryTime = widget.app.id != 'local.chappy.recorder' ||
            (await _mediaChannel.invokeMethod<bool>(
                'readRecorderConfirmPreference')) != false;
        if (!mounted || ModalRoute.of(context)?.isCurrent != true) {
          throw StateError('Recorder page no longer foreground');
        }
        if (askEveryTime) {
      final approved = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) => AlertDialog(
          title: const Text('カメラ動画の録画'),
          content: Text('ミニアプリ「${widget.app.name}」がカメラで動画を録画します。'
              '${audio ? '音声も録音します。' : '音声は録音しません。'}'
              '${storage == 'private' ? '動画はChappy Playerの非公開領域に保存します。'
                  'アンインストールすると動画は消えます。' : '動画はギャラリーに公開保存します。'}'
              '${motionMode == 'pause' ? '静止中は録画を一時停止し、動きが戻ると再開します。カメラは休止中も使用されます。' : motionMode == 'stop' ? '静止時間を超えると録画を自動終了します。' : ''}'
               '${screenOff ? '画面OFFや他アプリ中も録画が続きます。録画中通知の停止ボタンから終了できます。'
                  : 'この段階ではアプリを離れると録画を停止します。'}'
               '録画中はAndroidの'
              'カメラ使用表示が有効になります。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false),
                child: const Text('キャンセル')),
            FilledButton(onPressed: () => Navigator.pop(dialog, true),
                child: const Text('今回の録画を許可')),
          ],
        ),
      );
      if (approved != true || !mounted ||
          ModalRoute.of(context)?.isCurrent != true) {
        throw StateError('Video permission prompt cancelled');
      }
        }
      }
      // Android runtime permission is checked on EVERY capture, even when the
      // one-session user confirmation is reused (revoked permissions fail).
      final osGranted = await _mediaChannel.invokeMethod<bool>(
          'requestMediaPermissions', {'types': needed});
      if (osGranted != true || !mounted ||
          ModalRoute.of(context)?.isCurrent != true) {
        throw StateError('Android camera or microphone permission unavailable');
      }
      // Release WebView camera tracks before binding CameraX to the same sensor.
      try {
        await _controller?.runJavaScript(
            'if (typeof window.__chappyStopMedia === "function") '
            'window.__chappyStopMedia();');
      } catch (_) {}
      await _mediaChannel.invokeMethod<bool>('stopNativeMic');
      final result = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'startNativeVideo', {
          'owner': widget.app.id, 'lens': lens, 'quality': quality,
          'audio': audio, 'storage': storage,
           'motionMode': motionMode,
           'motionIdleSeconds': motionIdleSeconds,
           'motionSensitivity': motionSensitivity,
           'screenOff': screenOff,
        });
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) {
        await _mediaChannel.invokeMethod<dynamic>('stopNativeVideo');
        throw StateError('Camera page no longer foreground');
      }
      if (result == null ||
          (result['state'] != 'starting' && result['state'] != 'recording')) {
        throw StateError('CameraX video recorder did not start');
      }
      if (mounted) setState(() => _nativeVideoActive = true);
      _screenOffVideo = screenOff && result['background'] == true;
      if (screenOff && !_screenOffVideo) {
        await _mediaChannel.invokeMethod<dynamic>('stopNativeVideo');
        throw StateError('Android camera foreground service did not start');
      }
      _lastVideoOptions = Map<String, dynamic>.from(options);
      unawaited(widget.logs.add(widget.app.id, 'info', 'native-video',
          'CameraX foreground recording initiated; storage=$storage audio=$audio'));
      return Map<String, dynamic>.from(result);
    } finally {
      _videoStartPending = false;
    }
  }

  /// Host-owned user preference: mini-app storage cannot silently
  /// modify the recording approval policy. Defaults to asking every time.
  Future<bool> _recorderAskEveryTime() async {
    if (widget.app.id != 'local.chappy.recorder' ||
        !canRequestChappyMedia(widget.app.permissions, ['camera'])) {
      throw StateError('Recorder confirmation settings unavailable');
    }
    final result = await _mediaChannel.invokeMethod<bool>(
        'readRecorderConfirmPreference');
    return result != false;
  }

  Future<bool> _setRecorderAskEveryTime(Map<String, dynamic> params) async {
    if (!mounted || _videoStartPending || _nativeVideoActive ||
        ModalRoute.of(context)?.isCurrent != true ||
        widget.app.id != 'local.chappy.recorder' ||
        !canRequestChappyMedia(widget.app.permissions, ['camera']) ||
        params['askEveryTime'] is! bool) {
      throw StateError('Recorder confirmation change not permitted');
    }
    final requested = params['askEveryTime'] as bool;
    final current = await _recorderAskEveryTime();
    if (requested == current) return current;
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) {
      throw StateError('Recorder page no longer foreground');
    }
    if (!requested) {
      // A one-time user-facing Flutter host confirmation is required to
      // disable future repeat prompts. Never let JS opt out silently.
      final approved = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) => AlertDialog(
          title: const Text('毎回の録画確認を省略'),
          content: const Text(
            '今後、このChappy Recorderで録画ボタンを押した際の'
            '「今回の録画を許可」を省略します。録画開始は引き続き本人の操作が必要です。'
            'Androidのカメラ・マイクの許可確認、使用中の緑点、画面OFF録画中の'
            '通知と停止ボタンは維持されます。設定からいつでも元に戻せます。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('キャンセル'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('次回から省略'),
            ),
          ],
        ),
      );
      if (approved != true || !mounted ||
          ModalRoute.of(context)?.isCurrent != true) {
        return current;
      }
    }
    final saved = await _mediaChannel.invokeMethod<bool>(
      'writeRecorderConfirmPreference', {'askEveryTime': requested});
    if (saved != true) throw StateError('Recording confirmation setting could not be saved');
    return requested;
  }

  Future<Map<String, dynamic>> _nativeVideoStatus() async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) {
      return {'state': 'idle', 'error': 'page-not-visible'};
    }
    final data = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'readNativeVideo');
    final current = Map<String, dynamic>.from(data ?? {'state': 'idle'});
    // Keep the red dot until the MP4 has actually finalized; then turn green.
    if (current['state'] == 'idle') {
      _screenOffVideo = false;
      if (_nativeVideoActive && mounted) setState(() => _nativeVideoActive = false);
    } else if ((current['state'] == 'recording' ||
        current['state'] == 'starting') && !_nativeVideoActive) {
      if (mounted) setState(() => _nativeVideoActive = true);
    }
    return current;
  }

  Future<Map<String, dynamic>> _stopNativeVideo() async {
    // Native CameraX finalization is asynchronous. Dark mode stays active,
    // and the dot only turns green after status reaches idle.
    final data = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'stopNativeVideo');
    return Map<String, dynamic>.from(data ?? {'state': 'idle'});
  }

  Future<bool> _setVideoDark(bool enabled) async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true ||
        (enabled && !_nativeVideoActive && !_darkSessionArmed)) {
      throw StateError('Cannot change recording display outside approved camera session');
    }
    final applied = await _mediaChannel.invokeMethod<bool>(
        'setVideoDark', {'enabled': enabled});
    final nowDark = enabled && applied == true;
    if (nowDark) _darkSessionArmed = true;
    if (!enabled) _darkSessionArmed = false;
    // Immersive sticky hides status/navigation bars, revealing them temporarily
    // on system edge swipes. Android retains control of camera/mic indicators.
    try {
      await SystemChrome.setEnabledSystemUIMode(
          nowDark ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge);
    } catch (error) {
      unawaited(widget.logs.add(widget.app.id, 'warning', 'video-immersive',
          'Failed to change system bar mode: $error'));
    }
    if (mounted) setState(() => _videoDark = nowDark);
    _darkVideoPollTimer?.cancel();
    _darkVideoPollTimer = null;
    if (nowDark) {
      _darkVideoPollTimer = Timer.periodic(const Duration(milliseconds: 400), (_) {
        if (_darkPollBusy || !mounted) return;
        _darkPollBusy = true;
        unawaited(_nativeVideoStatus().catchError((Object _) => <String, dynamic>{})
            .whenComplete(() { _darkPollBusy = false; }));
      });
    }
    return _videoDark;
  }

  /// Disk statistics for the app's private MP4 storage volume; no paths.
  Future<Map<String, dynamic>> _videoStorageInfo() async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true ||
        !canRequestChappyMedia(widget.app.permissions, ['camera'])) {
      throw StateError('Video storage information unavailable');
    }
    final info = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'readVideoStorage', {'owner': widget.app.id});
    if (info == null || info['totalBytes'] is! num ||
        info['availableBytes'] is! num) {
      throw const FormatException('Invalid Android storage information');
    }
    return Map<String, dynamic>.from(info);
  }

  Future<void> _setDarkSwipeBrightness(double brightness) async {
    if (!_videoDark || !mounted || !_darkSessionArmed ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    try {
      final changed = await _mediaChannel.invokeMethod<bool>(
          'setVideoBrightness', {'brightness': brightness});
      if (changed != true) {
        unawaited(widget.logs.add(widget.app.id, 'warning', 'dark-brightness',
            'Dark brightness gesture was not applied'));
      }
    } catch (error) {
      unawaited(widget.logs.add(widget.app.id, 'warning', 'dark-brightness',
          'Brightness change failed: $error'));
    }
  }

  /// A one-time foreground-session user confirmation, in addition to an
  /// install-time per-mini-app manifest capability. No Android permission is
  /// necessary for low-frequency motion sensors; vibration uses normal VIBRATE.
  Future<void> _approveNativeCapability(String capability, String label) async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true ||
        !widget.app.permissions.contains(capability)) {
      throw StateError('Native capability $capability not declared by mini-app');
    }
    if (_approvedNativeCapabilities.contains(capability)) return;
    if (_nativeCapabilityPromptPending) {
      throw StateError('Another native capability confirmation is open');
    }
    _nativeCapabilityPromptPending = true;
    try {
      final allowed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) => AlertDialog(
          title: Text('$label の使用'),
          content: Text('ミニアプリ「${widget.app.name}」が$labelを使用します。'
              'このミニアプリの画面を開いている間だけ許可します。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false),
                child: const Text('許可しない')),
            FilledButton(onPressed: () => Navigator.pop(dialog, true),
                child: const Text('この画面で許可')),
          ],
        ),
      );
      if (allowed != true || !mounted ||
          ModalRoute.of(context)?.isCurrent != true) {
        throw StateError('Native capability permission cancelled');
      }
      _approvedNativeCapabilities.add(capability);
    } finally {
      _nativeCapabilityPromptPending = false;
    }
  }

  /// Native SAF transports binary file bytes; JS only gets opaque handles.
  Future<Map<String, dynamic>> _binaryAssetTransferStatus() async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true ||
        !widget.app.permissions.contains('files') ||
        !_approvedNativeCapabilities.contains('files')) {
      return const {'active': false, 'phase': 'idle'};
    }
    final result = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'binaryAssetTransferStatus', {'owner': widget.app.id});
    return Map<String, dynamic>.from(
        result ?? const {'active': false, 'phase': 'idle'});
  }

  Future<bool> _cancelBinaryAssetTransfer() async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true ||
        !widget.app.permissions.contains('files') ||
        !_approvedNativeCapabilities.contains('files')) {
      return false;
    }
    return await _mediaChannel.invokeMethod<bool>(
        'cancelBinaryAssetTransfer', {'owner': widget.app.id}) ?? false;
  }

  Future<Map<String, dynamic>> _importBinaryAsset() async {
    await _approveNativeCapability('files', 'ファイルの選択・保存');
    final result = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'importBinaryAsset', {'owner': widget.app.id});
    return Map<String, dynamic>.from(result ?? const {'status': 'cancelled'});
  }

  Future<List<Map<String, dynamic>>> _listBinaryAssets() async {
    await _approveNativeCapability('files', 'ファイルの選択・保存');
    final values = await _mediaChannel.invokeListMethod<dynamic>(
        'listBinaryAssets', {'owner': widget.app.id});
    return (values ?? const [])
        .map((entry) => Map<String, dynamic>.from(entry as Map)).toList();
  }

  Future<Map<String, dynamic>> _exportBinaryAsset(Map<String, dynamic> params) async {
    final id = params['id'];
    if (id is! String || !RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
      throw const FormatException('Invalid asset ID');
    }
    await _approveNativeCapability('files', 'ファイルの選択・保存');
    final result = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'exportBinaryAsset', {'owner': widget.app.id, 'id': id});
    return Map<String, dynamic>.from(result ?? const {'status': 'cancelled'});
  }

  Future<Map<String, dynamic>> _exportCompressedAssetZip(
      Map<String, dynamic> params) async {
    final id = params['id'];
    final requestedLevel = params['level'];
    if (id is! String || !RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
      throw const FormatException('Invalid binary asset ID');
    }
    final levels = <String, int>{'fast': 1, 'balanced': 6, 'max': 9};
    if (requestedLevel is! String || !levels.containsKey(requestedLevel)) {
      throw const FormatException('Unsupported ZIP compression preset');
    }
    await _approveNativeCapability('files', 'ファイルの選択・保存');
    final result = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'exportCompressedAssetZip', {
      'owner': widget.app.id,
      'id': id,
      'level': levels[requestedLevel],
    });
    return Map<String, dynamic>.from(
        result ?? const {'status': 'cancelled'});
  }

  Future<bool> _deleteBinaryAsset(Map<String, dynamic> params) async {
    final id = params['id'];
    if (id is! String || !RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
      throw const FormatException('Invalid asset ID');
    }
    await _approveNativeCapability('files', 'ファイルの選択・保存');
    return await _mediaChannel.invokeMethod<bool>(
        'deleteBinaryAsset', {'owner': widget.app.id, 'id': id}) ?? false;
  }

  Future<Map<String, dynamic>> _pickDocumentText() async {
    await _approveNativeCapability('files', 'ファイルの選択・保存');
    final data = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'pickDocumentText');
    return Map<String, dynamic>.from(
        data ?? const {'status': 'cancelled'});
  }

  Future<Map<String, dynamic>> _saveDocumentText(
      Map<String, dynamic> params) async {
    final name = params['fileName'];
    final text = params['text'];
    if (name is! String || text is! String) {
      throw const FormatException('Invalid document request');
    }
    final lower = name.toLowerCase();
    final supported = <String>['.txt', '.json', '.csv', '.md']
        .any((extension) => lower.endsWith(extension));
    if (!supported || name.length > 100 || name.trim().isEmpty ||
        name.contains('/') || name.contains(String.fromCharCode(92)) ||
        name.runes.any((unit) => unit < 32) ||
        utf8.encode(text).length > 32 * 1024) {
      throw const FormatException('Invalid filename or document text exceeds 32KiB');
    }
    await _approveNativeCapability('files', 'ファイルの選択・保存');
    final data = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'saveDocumentText', {'fileName': name, 'text': text});
    return Map<String, dynamic>.from(
        data ?? const {'status': 'cancelled'});
  }

  /// Mini-apps may only call a TLS game server after declaring network
  /// permission and the user approves this exact server for this foreground
  /// session. Incoming messages cannot invoke privileged host operations.
  Future<Uri> _approveGameOrigin(String url, {required bool websocket}) async {
    final uri = GameNetworkPolicy.validate(url, websocket: websocket);
    await _approveNativeCapability('network', '暗号化サーバー通信');
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) {
      throw StateError('Game server permission dialog requires foreground app');
    }
    final origin = GameNetworkPolicy.origin(uri);
    if (_approvedGameOrigins.contains(origin)) return uri;
    if (_gameOriginPromptPending) {
      throw StateError('Another game server approval is already open');
    }
    _gameOriginPromptPending = true;
    try {
      final approved = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (dialog) => AlertDialog(
          title: const Text('ゲームサーバーへの接続確認'),
          content: Text('ミニアプリ「${widget.app.name}」が次のサーバーへ通信しようとしています。\n\n'
              '$origin\n\n送信したデータはサーバー管理者に届きます。'
              '信頼できる接続先だけ許可してください。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false),
                child: const Text('拒否')),
            FilledButton(onPressed: () => Navigator.pop(dialog, true),
                child: const Text('この画面だけ許可')),
          ],
        ),
      );
      if (approved != true || !mounted ||
          ModalRoute.of(context)?.isCurrent != true ||
          !widget.app.permissions.contains('network')) {
        throw StateError('Game server connection denied');
      }
      _approvedGameOrigins.add(origin);
      return uri;
    } finally {
      _gameOriginPromptPending = false;
    }
  }

  bool _gameNetworkAllowed() =>
      mounted && ModalRoute.of(context)?.isCurrent == true &&
      widget.app.permissions.contains('network') &&
      _approvedNativeCapabilities.contains('network');

  Future<Map<String, dynamic>> _gameHttpRequest(
      Map<String, dynamic> params) async {
    final url = params['url'];
    final method = params['method'] ?? 'GET';
    final body = params['body'] ?? '';
    if (url is! String || method is! String || body is! String ||
        (method != 'GET' && method != 'POST') ||
        utf8.encode(body).length > GameNetworkPolicy.maxMessageBytes) {
      throw const FormatException('Invalid HTTPS request');
    }
    final uri = await _approveGameOrigin(url, websocket: false);
    return _gameNetwork.request(uri, method, body);
  }

  Future<Map<String, dynamic>> _gameSocketConnect(
      Map<String, dynamic> params) async {
    final url = params['url'];
    if (url is! String) throw const FormatException('Invalid WSS URL');
    final requestEpoch = _gameConnectEpoch;
    final uri = await _approveGameOrigin(url, websocket: true);
    if (requestEpoch != _gameConnectEpoch || !_gameNetworkAllowed()) {
      throw StateError('WSS connection was cancelled before approval');
    }
    return _gameNetwork.connect(uri);
  }

  bool _gameSocketSend(Map<String, dynamic> params) {
    if (!_gameNetworkAllowed()) return false;
    final text = params['text'];
    if (text is! String) {
      throw const FormatException('Game message must be text');
    }
    return _gameNetwork.send(text);
  }

  Map<String, dynamic> _gameSocketPoll() =>
      _gameNetworkAllowed() ? _gameNetwork.poll() :
      const {'connected': false, 'messages': <String>[], 'dropped': 0};

  bool _gameSocketClose() {
    ++_gameConnectEpoch; // Also cancels requests awaiting a permission dialog.
    _gameNetwork.close();
    return true;
  }

  Future<Map<String, dynamic>> _availableMotionSensors() async {
    await _approveNativeCapability('motion', '動きセンサー');
    final output = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'availableMotionSensors');
    return Map<String, dynamic>.from(output ?? const {});
  }

  Future<bool> _hasHapticMotor() async {
    await _approveNativeCapability('haptics', '振動');
    return await _mediaChannel.invokeMethod<bool>('hasHapticMotor') ?? false;
  }

  Future<Map<String, dynamic>> _sampleMotion(Map<String, dynamic> params) async {
    const permitted = <String>{
      'accelerometer', 'gyroscope', 'magnetometer',
      'gravity', 'linearAcceleration',
    };
    final type = params['type'];
    if (type is! String || !permitted.contains(type)) {
      throw const FormatException('Unknown motion sensor type');
    }
    await _approveNativeCapability('motion', '動きセンサー');
    final now = _nativeApiClock.elapsedMilliseconds;
    if (now - _lastMotionSampleAt < 100) {
      throw StateError('Sensor samples are rate-limited to 10 Hz');
    }
    _lastMotionSampleAt = now;
    final output = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'sampleMotion', {'type': type});
    return Map<String, dynamic>.from(output ?? const {'available': false});
  }

  Future<bool> _playHaptic(Map<String, dynamic> params) async {
    const permitted = <String>{'tick', 'click', 'heavy'};
    final effect = params['effect'];
    if (effect is! String || !permitted.contains(effect)) {
      throw const FormatException('Unknown haptic preset');
    }
    await _approveNativeCapability('haptics', '振動');
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }
    return await _mediaChannel.invokeMethod<bool>(
        'playHaptic', {'effect': effect}) ?? false;
  }

  Future<Map<String, dynamic>> _restorePrivateVideosZip() async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true ||
        !canRequestChappyMedia(widget.app.permissions, ['camera'])) {
      throw StateError('Private ZIP restore requires a foreground camera-enabled mini-app');
    }
    final response = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'restorePrivateVideosZip', {'owner': widget.app.id});
    return Map<String, dynamic>.from(
        response ?? const {'status': 'cancelled'});
  }

  Future<Map<String, dynamic>> _backupPrivateVideosZip() async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true ||
        !canRequestChappyMedia(widget.app.permissions, ['camera'])) {
      throw StateError('Private video backup requires a foreground camera-enabled mini-app');
    }
    final output = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'backupPrivateVideosZip', {'owner': widget.app.id});
    return Map<String, dynamic>.from(output ?? const {'status': 'cancelled'});
  }

  Future<Map<String, dynamic>> _exportPrivateVideo(
      Map<String, dynamic> params) async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true ||
        !canRequestChappyMedia(widget.app.permissions, ['camera']) ||
        params['id'] is! String) {
      throw StateError('Video export requires foreground camera capability');
    }
    final result = await _mediaChannel.invokeMapMethod<String, dynamic>(
        'exportPrivateVideo',
        {'owner': widget.app.id, 'id': params['id']});
    return Map<String, dynamic>.from(result ?? const {'status': 'cancelled'});
  }

  Future<List<Map<String, dynamic>>> _listPrivateVideos() async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true ||
        !canRequestChappyMedia(widget.app.permissions, ['camera'])) {
      throw StateError('Video library not available to this app');
    }
    final videos = await _mediaChannel.invokeListMethod<dynamic>(
        'listPrivateVideos', {'owner': widget.app.id});
    return (videos ?? [])
        .map((item) => Map<String, dynamic>.from(item as Map))
        .toList();
  }

  Future<bool> _openPrivateVideo(Map<String, dynamic> params) async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true ||
        !canRequestChappyMedia(widget.app.permissions, ['camera']) ||
        params['id'] is! String) {
      throw StateError('Video file cannot be opened');
    }
    return await _mediaChannel.invokeMethod<bool>(
        'openPrivateVideo', {'owner': widget.app.id, 'id': params['id']}) ?? false;
  }

  Future<bool> _deletePrivateVideo(Map<String, dynamic> params) async {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true ||
        !canRequestChappyMedia(widget.app.permissions, ['camera']) ||
        params['id'] is! String) {
      throw StateError('Video deletion not permitted');
    }
    final id = params['id'] as String;
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialog) => AlertDialog(
        title: const Text('非公開動画を削除'),
        content: Text('$id を完全に削除しますか？元に戻せません。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false),
              child: const Text('キャンセル')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true),
              child: const Text('削除する')),
        ],
      ),
    );
    if (confirmed != true || !mounted ||
        ModalRoute.of(context)?.isCurrent != true) { return false; }
    return await _mediaChannel.invokeMethod<bool>(
        'deletePrivateVideo', {'owner': widget.app.id, 'id': id}) ?? false;
  }

  void _armWatchdog() {
    _loadWatchdog?.cancel();
    _loadWatchdog = Timer(const Duration(seconds: 20), () {
      if (!mounted || !_loading || _fatal != null) { return; }
      const detail = 'ミニアプリの読み込みが20秒以内に終わりませんでした。'
          '端末セルフチェックと診断ログを確認してください。';
      setState(() {
        _fatal = detail;
        _loading = false;
      });
      unawaited(widget.logs.add(widget.app.id, 'error', 'webview-timeout',
          '$detail (last progress: $_loadProgress%)'));
    });
  }

  Future<void> _preflight(LocalAppServer server) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4);
    try {
      final request = await client.getUrl(server.url)
          .timeout(const Duration(seconds: 5));
      final response = await request.close()
          .timeout(const Duration(seconds: 5));
      final html = await utf8.decoder.bind(response).join()
          .timeout(const Duration(seconds: 5));
      if (response.statusCode != HttpStatus.ok ||
          !html.contains('/__chappy_boot.js')) {
        throw StateError('ローカルサーバーの応答が不正です'
            ' (HTTP ${response.statusCode})');
      }
      await widget.logs.add(widget.app.id, 'info', 'server',
          'Loopback preflight OK (HTTP 200, injected bridge script)');
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _retry() async {
    if (!mounted) { return; }
    _loadWatchdog?.cancel();
    setState(() {
      _fatal = null;
      _loading = true;
      _loadProgress = 0;
    });
    try {
      final server = _server;
      final controller = _controller;
      if (server == null || controller == null) {
        await _initialize();
      } else {
        await _preflight(server);
        _armWatchdog();
        await controller.loadRequest(server.url);
      }
    } catch (error, stack) {
      await widget.logs.add(widget.app.id, 'error', 'runner-retry', '$error\n$stack');
      if (mounted) {
        _loadWatchdog?.cancel();
        setState(() {
          _fatal = error.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _checkBridgeHealth(WebViewController controller) async {
    try {
      final result = await controller.runJavaScriptReturningResult(
          'Boolean(window.Chappy && window.ChappyHost && '
          'typeof window.__chappyResolve === "function")');
      final ready = result == true || result.toString() == 'true';
      await widget.logs.add(widget.app.id,
          ready ? 'info' : 'error',
          'bridge-health',
          ready ? 'JavaScript bridge initialized' : 'JavaScript bridge not initialized');
      if (!ready && mounted) {
        setState(() {
          _fatal = 'WebViewのページは表示されましたが、'
              'JavaScriptブリッジの初期化に失敗しました。診断ログを確認してください。';
          _loading = false;
        });
      }
    } catch (error) {
      await widget.logs.add(widget.app.id, 'error', 'bridge-health',
          'Failed to probe JavaScript bridge: $error');
    }
  }

  Future<void> _initialize() async {
    try {
      final server = LocalAppServer(widget.repository.currentDir(widget.app.id));
      await server.start();
      if (!mounted) {
        await server.close();
        return;
      }
      _server = server;
      await _preflight(server);
      final controller = WebViewController(
        onPermissionRequest: (request) {
          unawaited(_handleMediaPermission(request));
        },
      );
      await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      await controller.setBackgroundColor(const Color(0xFF111827));
      await controller.addJavaScriptChannel(
        'ChappyHost',
        onMessageReceived: (msg) => unawaited(_handleMessage(msg.message)),
      );
      await controller.setOnConsoleMessage((message) {
        unawaited(widget.logs.add(
          widget.app.id,
          message.level.toString(),
          'console',
          message.message,
        ));
      });
      await controller.setNavigationDelegate(NavigationDelegate(
        onProgress: (progress) {
          if (mounted && _loading) {
            setState(() => _loadProgress = progress);
          }
        },
        onPageStarted: (_) {
          unawaited(widget.logs.add(widget.app.id, 'info', 'webview',
              'Main page navigation started'));
        },
        onNavigationRequest: (request) {
          // Strictly prevent top-level navigation away from this mini-app.
          final target = Uri.tryParse(request.url);
          final allowed = target != null &&
              target.scheme == server.url.scheme &&
              target.host == server.url.host &&
              target.port == server.url.port;
          if (!allowed) {
            unawaited(widget.logs.add(widget.app.id, 'warning',
                'navigation', 'Blocked navigation to external origin'));
          }
          return allowed ? NavigationDecision.navigate : NavigationDecision.prevent;
        },
        onWebResourceError: (error) {
          final mainFrame = error.isForMainFrame != false;
          final detail = 'WebView error ${error.errorCode}: ${error.description}';
          unawaited(widget.logs.add(widget.app.id, 'error',
              mainFrame ? 'webview-main-frame' : 'webview-resource', detail));
          if (mainFrame && mounted) {
            _loadWatchdog?.cancel();
            setState(() {
              _fatal = detail;
              _loading = false;
            });
          }
        },
        onPageFinished: (_) {
          _loadWatchdog?.cancel();
          if (mounted && _fatal == null) {
            setState(() {
              _loading = false;
              _loadProgress = 100;
            });
            unawaited(widget.logs.add(widget.app.id, 'info', 'performance',
                'First page loaded in ${_startTime.elapsedMilliseconds} ms'));
            unawaited(_checkBridgeHealth(controller));
            if ((widget.openRecorderSettings || widget.openRecorderScreenOffOption) &&
                !_recorderSettingsOpened &&
                widget.app.id == 'local.chappy.recorder') {
              _recorderSettingsOpened = true;
              // Fixed UI navigation only; never click a capture control.
              if (widget.openRecorderScreenOffOption) {
                unawaited(_showScreenOffOption(controller));
              } else {
                unawaited(_showRecorderSettings(controller));
              }
            }
          }
        },
      ));
      if (!mounted) { return; }
      setState(() => _controller = controller);
      _armWatchdog();
      await controller.loadRequest(server.url);
      await widget.logs.add(widget.app.id, 'info', 'runner', 'Started ${widget.app.version}');
    } catch (error, stack) {
      _loadWatchdog?.cancel();
      final server = _server;
      _server = null;
      if (server != null) { await server.close(); }
      await widget.logs.add(widget.app.id, 'error', 'runner', '$error\n$stack');
      if (mounted) {
        setState(() {
          _fatal = error.toString();
          _loading = false;
        });
      }
    }
  }


  /// Explicit handoff only: user reviews the exact prompt, and Android opens
  /// its chooser or a browser. This never submits a ChatGPT message or reads
  /// another application's UI/output. Not available to generic mini-app IDs.
  Future<Map<String, String>> _handleTextHandoff(
      String method, Map<String, dynamic> params) async {
    if (!MiniAppHandoffPolicy.isAllowed(widget.app.id)) {
      throw const FormatException('このミニアプリには指示受け渡し権限がありません');
    }
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) {
      throw StateError('画面が前面にないため実行できません');
    }
    if (_handoffPending) {
      throw StateError('別の操作確認が進行中です');
    }
    final text = method == 'handoff.openChatGPT'
        ? null : MiniAppHandoffPolicy.requirePrompt(params['text']);
    _handoffPending = true;
    try {
      final action = switch (method) {
        'handoff.copyPrompt' => '指示をコピー',
        'handoff.sharePrompt' => 'Androidの共有画面に渡す',
        'handoff.openChatGPT' => 'ChatGPTをブラウザで開く',
        _ => throw const FormatException('未対応の受け渡し操作です'),
      };
      final approved = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text(action),
          content: SingleChildScrollView(child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('本人が選択・送信を行う操作です。自動送信や回答取得は行いません。'),
              if (text != null) ...[
                const SizedBox(height: 12),
                Text(text, maxLines: 12, overflow: TextOverflow.ellipsis),
              ],
            ],
          )),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('キャンセル'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('続行'),
            ),
          ],
        ),
      );
      if (approved != true || !mounted ||
          ModalRoute.of(context)?.isCurrent != true) {
        return {'status': 'cancelled'};
      }
      if (method == 'handoff.copyPrompt') {
        await Clipboard.setData(ClipboardData(text: text!));
        return {'status': 'copied'};
      }
      final String? result = await _handoffChannel.invokeMethod<String>(
        method == 'handoff.sharePrompt' ? 'shareText' : 'openChatGPT',
        method == 'handoff.sharePrompt' ? {'text': text} : <String, dynamic>{},
      );
      return {'status': result ?? 'unknown'};
    } finally {
      _handoffPending = false;
    }
  }

  Future<void> _handleMessage(String input) async {
    if (input.length > 256 * 1024) {
      await widget.logs.add(widget.app.id, 'warning', 'bridge', 'Message too large');
      return;
    }
    String requestId = '';
    try {
      final message = jsonDecode(input) as Map<String, dynamic>;
      requestId = message['requestId'] is String ? message['requestId'] as String : '';
      final method = message['method'];
      final params = message['params'];
      if (method is! String || params is! Map<String, dynamic>) {
        throw const FormatException('Invalid bridge message');
      }
      dynamic value;
      switch (method) {
        case 'handoff.copyPrompt':
        case 'handoff.sharePrompt':
        case 'handoff.openChatGPT':
          value = await _handleTextHandoff(method, params);
          break;
        case 'storage.get':
          value = await _storage.get(widget.app.id, _key(params));
          break;
        case 'storage.set':
          await _storage.set(widget.app.id, _key(params), params['value']);
          value = true;
          break;
        case 'storage.remove':
          await _storage.remove(widget.app.id, _key(params));
          value = true;
          break;
        case 'info.get':
          value = {'id': widget.app.id, 'version': widget.app.version, 'player': '0.1.0'};
          break;
        case 'microphone.start':
          value = await _startNativeMic();
          break;
        case 'microphone.levels':
          value = await _nativeMicLevels();
          break;
        case 'microphone.stop':
          value = await _stopNativeMic();
          break;
        case 'video.start':
          value = await _startNativeVideo(params);
          break;
        case 'video.confirmation.get':
          value = await _recorderAskEveryTime();
          break;
        case 'video.confirmation.set':
          value = await _setRecorderAskEveryTime(params);
          break;
        case 'video.status':
          value = await _nativeVideoStatus();
          break;
        case 'video.stop':
          value = await _stopNativeVideo();
          break;
        case 'video.dark':
          value = await _setVideoDark(params['enabled'] == true);
          break;
        case 'video.storageInfo':
          value = await _videoStorageInfo();
          break;
        case 'video.list':
          value = await _listPrivateVideos();
          break;
        case 'video.open':
          value = await _openPrivateVideo(params);
          break;
        case 'video.delete':
          value = await _deletePrivateVideo(params);
          break;
        case 'video.export':
          value = await _exportPrivateVideo(params);
          break;
        case 'video.backupZip':
          value = await _backupPrivateVideosZip();
          break;
        case 'video.restoreZip':
          value = await _restorePrivateVideosZip();
          break;
        case 'files.transferStatus':
          value = await _binaryAssetTransferStatus();
          break;
        case 'files.cancelTransfer':
          value = await _cancelBinaryAssetTransfer();
          break;
        case 'files.importAsset':
          value = await _importBinaryAsset();
          break;
        case 'files.listAssets':
          value = await _listBinaryAssets();
          break;
        case 'files.exportCompressedZip':
          value = await _exportCompressedAssetZip(params);
          break;
        case 'files.exportAsset':
          value = await _exportBinaryAsset(params);
          break;
        case 'files.deleteAsset':
          value = await _deleteBinaryAsset(params);
          break;
        case 'files.pickText':
          value = await _pickDocumentText();
          break;
        case 'files.saveText':
          value = await _saveDocumentText(params);
          break;
        case 'network.request':
          value = await _gameHttpRequest(params);
          break;
        case 'network.connect':
          value = await _gameSocketConnect(params);
          break;
        case 'network.send':
          value = _gameSocketSend(params);
          break;
        case 'network.poll':
          value = _gameSocketPoll();
          break;
        case 'network.close':
          value = _gameSocketClose();
          break;
        case 'motion.available':
          value = await _availableMotionSensors();
          break;
        case 'haptics.available':
          value = await _hasHapticMotor();
          break;
        case 'motion.sample':
          value = await _sampleMotion(params);
          break;
        case 'haptics.play':
          value = await _playHaptic(params);
          break;
        case 'log':
          final text = params['message'];
          if (text is! String) { throw const FormatException('message must be text'); }
          await widget.logs.add(widget.app.id, 'info', 'miniapp', text);
          value = true;
          break;
        case 'diagnostic.error':
        case 'diagnostic.rejection':
          await widget.logs.add(widget.app.id, 'error', method,
              '${params['message'] ?? ''}\n${params['stack'] ?? ''}');
          return;
        default:
          throw FormatException('Unsupported API: $method');
      }
      if (requestId.isNotEmpty) { await _respond(requestId, ok: true, value: value); }
    } catch (error) {
      await widget.logs.add(widget.app.id, 'error', 'bridge', '$error');
      if (requestId.isNotEmpty) { await _respond(requestId, ok: false, error: '$error'); }
    }
  }

  String _key(Map<String, dynamic> params) {
    final key = params['key'];
    if (key is! String || key.isEmpty || key.length > 100) {
      throw const FormatException('Invalid storage key');
    }
    return key;
  }

  Future<void> _respond(String requestId, {required bool ok, dynamic value, String? error}) async {
    final controller = _controller;
    if (controller == null || !mounted) { return; }
    final payload = jsonEncode({
      'requestId': requestId,
      'ok': ok,
      if (ok) 'value': value else 'error': error,
    });
    try {
      await controller.runJavaScript('window.__chappyResolve($payload);');
    } catch (_) {
      // Page may already be closing.
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _mediaChannel.setMethodCallHandler(null);
    _darkVideoPollTimer?.cancel();
    _gameNetwork.pause();
    unawaited(_stopMedia());
    _loadWatchdog?.cancel();
    final server = _server;
    if (server != null) { unawaited(server.close()); }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: _videoDark ? null : AppBar(
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(widget.app.name, style: const TextStyle(fontSize: 16)),
          Text(widget.app.version, style: Theme.of(context).textTheme.labelSmall),
        ]),
        actions: [
          IconButton(
            tooltip: 'このアプリのログ',
            onPressed: () {
              unawaited(_stopMedia());
              Navigator.of(context).pushNamed('/logs', arguments: widget.app.id);
            },
            icon: const Icon(Icons.bug_report_outlined),
          ),
        ],
      ),
      body: Stack(children: [
        if (_controller != null)
          Positioned.fill(child: WebViewWidget(controller: _controller!)),
        if (_fatal != null)
          Positioned.fill(child: ColoredBox(
            color: const Color(0xFF111827),
            child: Center(child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.error_outline, size: 44, color: Colors.orangeAccent),
                const SizedBox(height: 12),
                const Text('ミニアプリの起動に失敗しました',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                const SizedBox(height: 12),
                SelectableText(_fatal!, textAlign: TextAlign.center),
                const SizedBox(height: 20),
                FilledButton.icon(
                  onPressed: _retry,
                  icon: const Icon(Icons.refresh),
                  label: const Text('もう一度読み込む'),
                ),
                TextButton.icon(
                  onPressed: () => Navigator.of(context).pushNamed(
                    '/logs', arguments: widget.app.id),
                  icon: const Icon(Icons.bug_report_outlined),
                  label: const Text('このアプリの診断ログを開く'),
                ),
              ]),
            )),
          )),
        if (_loading && _fatal == null)
          Positioned.fill(child: ColoredBox(
            color: const Color(0xFF111827),
            child: Center(child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(),
                const SizedBox(height: 12),
                Text('読み込み中… $_loadProgress%'),
              ],
            )),
          )),
        if (_videoDark)
          Positioned.fill(child: ColoredBox(
            color: Colors.black,
            // Visible 8px red/green LED with a larger invisible gesture zone.
            // Double tap restores the UI; horizontal right = max and
            // horizontal left = min per-window brightness while dark.
            child: SafeArea(child: Align(
              alignment: Alignment.topRight,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onDoubleTap: () => unawaited(_setVideoDark(false)),
                onHorizontalDragStart: (_) => _darkHorizontalDrag = 0,
                onHorizontalDragUpdate: (details) {
                  _darkHorizontalDrag += details.delta.dx;
                },
                onHorizontalDragEnd: (_) {
                  final swipe = _darkHorizontalDrag;
                  _darkHorizontalDrag = 0;
                  if (swipe >= 24) {
                    unawaited(_setDarkSwipeBrightness(1.0));
                  } else if (swipe <= -24) {
                    unawaited(_setDarkSwipeBrightness(0.01));
                  }
                },
                onHorizontalDragCancel: () => _darkHorizontalDrag = 0,
                child: SizedBox(width: 96, height: 88,
                  child: Align(alignment: Alignment.topRight,
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Container(width: 8, height: 8,
                        decoration: BoxDecoration(
                          color: _nativeVideoActive ? Colors.redAccent : Colors.greenAccent,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            )),
          )),
      ]),
    );
  }
}
