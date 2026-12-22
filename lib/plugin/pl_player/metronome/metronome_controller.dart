import 'dart:async';
import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:io' show Platform;
import 'dart:math' show max;

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

enum MetronomeMode {
  off('关闭'),
  mixed('混合'),
  metronomeOnly('仅节拍器')
  ;

  final String label;
  const MetronomeMode(this.label);

  MetronomeMode get next => switch (this) {
    MetronomeMode.off => MetronomeMode.mixed,
    MetronomeMode.mixed => MetronomeMode.metronomeOnly,
    MetronomeMode.metronomeOnly => MetronomeMode.off,
  };
}

enum MetronomeStatus { idle, analyzing, ready, error }

class BpmTrackData {
  final double bpm;
  final double phaseOffsetSec;
  final bool isSteady;
  final double confidence;
  final int downbeatIndex;
  final List<double> beatsSec;
  final double durationSec;
  final int analysisTimeMs;
  final int sourceSampleRate;

  // User-tuned overrides (persisted in local cache per track)
  double tempoMultiplier;
  double customBpm;
  double customPhaseOffsetSec;
  int downbeatShift;

  BpmTrackData({
    required this.bpm,
    required this.phaseOffsetSec,
    required this.isSteady,
    required this.confidence,
    required this.downbeatIndex,
    required this.beatsSec,
    required this.durationSec,
    required this.analysisTimeMs,
    this.sourceSampleRate = 0,
    this.tempoMultiplier = 1.0,
    double? customBpm,
    double? customPhaseOffsetSec,
    int? downbeatShift,
  }) : customBpm = customBpm ?? bpm,
       customPhaseOffsetSec = customPhaseOffsetSec ?? phaseOffsetSec,
       downbeatShift = downbeatShift ?? downbeatIndex;

  double get effectiveBpm => customBpm * tempoMultiplier;

  Map<String, dynamic> toJson() => {
    'bpm': bpm,
    'phaseOffsetSec': phaseOffsetSec,
    'isSteady': isSteady,
    'confidence': confidence,
    'downbeatIndex': downbeatIndex,
    // In steady mode we only need bpm & phaseOffsetSec (tiny cache entry).
    // In variable mode store rounded beats (millisecond precision).
    'beatsSec': isSteady
        ? const <double>[]
        : beatsSec.map((e) => (e * 1000).round() / 1000.0).toList(),
    'durationSec': durationSec,
    'analysisTimeMs': analysisTimeMs,
    'sourceSampleRate': sourceSampleRate,
    'tempoMultiplier': tempoMultiplier,
    'customBpm': customBpm,
    'customPhaseOffsetSec': customPhaseOffsetSec,
    'downbeatShift': downbeatShift,
  };

  factory BpmTrackData.fromJson(Map<String, dynamic> map) {
    final beatsRaw = map['beatsSec'];
    final beats = beatsRaw is List
        ? beatsRaw.map((e) => (e as num).toDouble()).toList()
        : <double>[];
    final bpm = (map['bpm'] as num).toDouble();
    final phase = (map['phaseOffsetSec'] as num).toDouble();
    final downbeat = (map['downbeatIndex'] as num?)?.toInt() ?? 0;
    return BpmTrackData(
      bpm: bpm,
      phaseOffsetSec: phase,
      isSteady: map['isSteady'] as bool? ?? true,
      confidence: (map['confidence'] as num?)?.toDouble() ?? 0.5,
      downbeatIndex: downbeat,
      beatsSec: beats,
      durationSec: (map['durationSec'] as num?)?.toDouble() ?? 0.0,
      analysisTimeMs: (map['analysisTimeMs'] as num?)?.toInt() ?? 0,
      sourceSampleRate: (map['sourceSampleRate'] as num?)?.toInt() ?? 0,
      tempoMultiplier: (map['tempoMultiplier'] as num?)?.toDouble() ?? 1.0,
      customBpm: (map['customBpm'] as num?)?.toDouble() ?? bpm,
      customPhaseOffsetSec:
          (map['customPhaseOffsetSec'] as num?)?.toDouble() ?? phase,
      downbeatShift: (map['downbeatShift'] as num?)?.toInt() ?? downbeat,
    );
  }
}

/// Manages Android-native BPM analysis, local Hive caching, and sample-accurate
/// AudioTrack metronome playback synchronized to [PlPlayerController].
class MetronomeController {
  static const _channel = MethodChannel('com.example.piliplus/metronome');
  static const double maxDurationSec = 1200.0; // 20 minutes hard limit
  static const double warnDurationSec = 600.0; // 10 minutes soft warning
  static const double minDurationSec = 3.0;
  static const int _maxCacheEntries = 100;

  static int? _cachedNativeSampleRate;

  /// Returns Android hardware native output sample rate (typically 48000 Hz)
  /// so libmpv can resample all tracks onto the unified FastMixer path.
  static Future<int> getNativeSampleRate() async {
    if (!Platform.isAndroid) return 48000;
    if (_cachedNativeSampleRate != null) return _cachedNativeSampleRate!;
    try {
      final rate = await _channel.invokeMethod<int>('getNativeSampleRate');
      if (rate != null && rate >= 44100 && rate <= 96000) {
        return _cachedNativeSampleRate = rate;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('getNativeSampleRate failed: $e');
    }
    return 48000;
  }

  final PlPlayerController _playerCtr;

  MetronomeController(this._playerCtr);

  bool get isSupported => Platform.isAndroid;

  final Rx<MetronomeMode> mode = MetronomeMode.off.obs;
  final Rx<MetronomeStatus> status = MetronomeStatus.idle.obs;
  final RxnString errorMessage = RxnString();
  final RxnString warningMessage = RxnString();
  final Rxn<BpmTrackData> trackData = Rxn<BpmTrackData>();

  late final RxInt timeSignature =
      (GStorage.setting.get(SettingBoxKey.metronomeTimeSig, defaultValue: 4)
              as int)
          .obs;
  late final RxDouble volume =
      ((GStorage.setting.get(
                    SettingBoxKey.metronomeVolume,
                    defaultValue: 0.85,
                  )
                  as num)
              .toDouble())
          .obs;
  late final RxDouble manualOffsetMs =
      ((GStorage.setting.get(
                    SettingBoxKey.metronomeOffsetMs,
                    defaultValue: 0.0,
                  )
                  as num)
              .toDouble())
          .obs;

  String? _currentTrackKey;
  int _analysisSeq = 0;
  bool _mutedByMetronome = false;
  int _lastPositionSyncWallMs = 0;
  MetronomeMode? _pendingModeAfterAnalysis;

  String? _computeTrackKey() {
    if (_playerCtr.isLive) return null;
    if (_playerCtr.isFileSource) {
      return 'file:${_playerCtr.dataSource.audioSource ?? _playerCtr.dataSource.videoSource}';
    }
    final cid = _playerCtr.cid;
    if (cid != null) {
      return 'cid:$cid';
    }
    final src =
        _playerCtr.dataSource.audioSource ?? _playerCtr.dataSource.videoSource;
    return src.isNotEmpty ? 'url:${src.hashCode}' : null;
  }

  /// Called whenever [PlPlayerController.setDataSource] loads a new video/episode.
  void onTrackChanged() {
    if (!isSupported) return;
    _analysisSeq++;
    _pendingModeAfterAnalysis = null;
    _invokeQuiet('cancelAnalyze');
    _invokeQuiet('clearTrack');
    _restoreMuteIfNeeded();

    mode.value = MetronomeMode.off;
    errorMessage.value = null;
    warningMessage.value = null;

    final key = _computeTrackKey();
    _currentTrackKey = key;

    if (key != null) {
      final cached = _loadFromCache(key);
      if (cached != null) {
        trackData.value = cached;
        status.value = MetronomeStatus.ready;
        _updateConfidenceWarning(cached);
        return;
      }
    }

    trackData.value = null;
    status.value = MetronomeStatus.idle;
  }

  /// Cycles Off -> Mixed -> MetronomeOnly -> Off with concise toast feedback.
  Future<void> cycleMode() async {
    if (!isSupported) return;
    final next = mode.value.next;
    await setMode(next, showToast: true);
  }

  /// Switches metronome mode; triggers on-demand BPM analysis if not yet ready.
  Future<void> setMode(MetronomeMode newMode, {bool showToast = false}) async {
    if (!isSupported) return;

    if (newMode == MetronomeMode.off) {
      _pendingModeAfterAnalysis = null;
      if (status.value == MetronomeStatus.analyzing) {
        cancelAnalysis();
      }
      mode.value = MetronomeMode.off;
      _restoreMuteIfNeeded();
      await _invokeQuiet('setEnabled', {'enabled': false});
      if (showToast) {
        SmartDialog.showToast('节拍器：已关闭');
      }
      return;
    }

    // Validate before activating or analyzing
    final guardErr = _validateCurrentSource();
    if (guardErr != null) {
      errorMessage.value = guardErr;
      status.value = MetronomeStatus.error;
      mode.value = MetronomeMode.off;
      _restoreMuteIfNeeded();
      SmartDialog.showToast(guardErr);
      return;
    }

    // If track is already analyzed & ready, switch immediately
    final data = trackData.value;
    if (status.value == MetronomeStatus.ready && data != null) {
      mode.value = newMode;
      await _applyActiveMode(newMode, data);
      if (showToast) {
        final effBpm = data.effectiveBpm * _playerCtr.playbackSpeed;
        SmartDialog.showToast(
          '节拍器：${newMode.label} (${effBpm.toStringAsFixed(1)} BPM)',
        );
      }
      return;
    }

    // Otherwise run on-demand analysis, then activate [newMode] automatically
    _pendingModeAfterAnalysis = newMode;
    mode.value = newMode;
    if (showToast) {
      SmartDialog.showToast('正在分析音轨 BPM，完成后自动开启${newMode.label}模式...');
    }
    await analyzeCurrentTrack(force: false);
  }

  String? _validateCurrentSource() {
    if (_playerCtr.isLive) {
      return '直播流不支持 BPM 分析与节拍器';
    }
    final audioUrl = _playerCtr.dataSource.audioSource;
    final videoUrl = _playerCtr.dataSource.videoSource;
    if ((audioUrl == null || audioUrl.isEmpty) && videoUrl.isEmpty) {
      return '当前视频没有可用的音频源';
    }
    final durSec = _playerCtr.durationInMilliseconds / 1000.0;
    if (durSec > maxDurationSec) {
      final mins = (durSec / 60.0).toStringAsFixed(1);
      return '视频时长 $mins 分钟，超过 20 分钟上限（完整解码占用过多内存与耗时），已拒绝 BPM 分析';
    }
    if (durSec > 0 && durSec < minDurationSec) {
      return '视频时长不足 3 秒，无法可靠识别 BPM';
    }
    return null;
  }

  Future<void> analyzeCurrentTrack({bool force = false}) async {
    if (!isSupported) return;
    final guardErr = _validateCurrentSource();
    if (guardErr != null) {
      errorMessage.value = guardErr;
      status.value = MetronomeStatus.error;
      mode.value = MetronomeMode.off;
      _pendingModeAfterAnalysis = null;
      _restoreMuteIfNeeded();
      SmartDialog.showToast(guardErr);
      return;
    }

    final key = _computeTrackKey();
    _currentTrackKey = key;

    if (!force && key != null) {
      final cached = _loadFromCache(key);
      if (cached != null) {
        trackData.value = cached;
        status.value = MetronomeStatus.ready;
        errorMessage.value = null;
        _updateConfidenceWarning(cached);
        final targetMode = _pendingModeAfterAnalysis ?? mode.value;
        _pendingModeAfterAnalysis = null;
        if (targetMode != MetronomeMode.off) {
          mode.value = targetMode;
          await _applyActiveMode(targetMode, cached);
        }
        return;
      }
    }

    final durSec = _playerCtr.durationInMilliseconds / 1000.0;
    if (durSec > warnDurationSec) {
      final mins = (durSec / 60.0).toStringAsFixed(1);
      warningMessage.value = '视频较长（$mins 分钟），完整分析需要数秒并消耗较多流量';
    } else {
      warningMessage.value = null;
    }

    final seq = ++_analysisSeq;
    status.value = MetronomeStatus.analyzing;
    errorMessage.value = null;

    final ds = _playerCtr.dataSource;
    final useAudio = ds.audioSource != null && ds.audioSource!.isNotEmpty;
    final source = useAudio ? ds.audioSource! : ds.videoSource;
    final isFile = ds is FileSource;

    try {
      final res = await _channel.invokeMapMethod<String, dynamic>('analyze', {
        'source': source,
        'headers': isFile
            ? const <String, String>{}
            : <String, String>{
                'User-Agent': BrowserUa.pc,
                'Referer': HttpString.baseUrl,
              },
        'durationSec': durSec,
        'isFileSource': isFile,
      });

      // Ignore stale result if track changed or cancelled while analyzing
      if (seq != _analysisSeq || key != _currentTrackKey) return;
      if (res == null) {
        throw PlatformException(code: 'NULL_RESULT', message: '分析返回空结果');
      }

      final beatsRaw = res['beatsSec'];
      final beatsList = beatsRaw is List
          ? beatsRaw.map((e) => (e as num).toDouble()).toList()
          : <double>[];

      final data = BpmTrackData(
        bpm: (res['bpm'] as num).toDouble(),
        phaseOffsetSec: (res['phaseOffsetSec'] as num).toDouble(),
        isSteady: res['isSteady'] as bool? ?? true,
        confidence: (res['confidence'] as num?)?.toDouble() ?? 0.5,
        downbeatIndex: (res['downbeatIndex'] as num?)?.toInt() ?? 0,
        beatsSec: beatsList,
        durationSec: (res['durationSec'] as num?)?.toDouble() ?? durSec,
        analysisTimeMs: (res['analysisTimeMs'] as num?)?.toInt() ?? 0,
        sourceSampleRate: (res['sourceSampleRate'] as num?)?.toInt() ?? 0,
      );

      trackData.value = data;
      status.value = MetronomeStatus.ready;
      errorMessage.value = null;
      _updateConfidenceWarning(data);

      if (key != null) {
        _saveToCache(key, data);
      }

      final targetMode = _pendingModeAfterAnalysis ?? mode.value;
      _pendingModeAfterAnalysis = null;
      if (targetMode != MetronomeMode.off) {
        mode.value = targetMode;
        await _applyActiveMode(targetMode, data);
        final effBpm = data.effectiveBpm * _playerCtr.playbackSpeed;
        SmartDialog.showToast(
          '识别完成：${effBpm.toStringAsFixed(1)} BPM（${targetMode.label}）',
        );
      } else {
        SmartDialog.showToast(
          '识别完成：${data.bpm.toStringAsFixed(1)} BPM',
        );
      }
    } on PlatformException catch (e) {
      if (seq != _analysisSeq) return;
      if (e.code == 'CANCELLED') {
        status.value = trackData.value != null
            ? MetronomeStatus.ready
            : MetronomeStatus.idle;
        return;
      }
      final msg = e.message ?? 'BPM 分析失败 (${e.code})';
      errorMessage.value = msg;
      status.value = MetronomeStatus.error;
      mode.value = MetronomeMode.off;
      _pendingModeAfterAnalysis = null;
      _restoreMuteIfNeeded();
      SmartDialog.showToast(msg);
    } catch (e) {
      if (seq != _analysisSeq) return;
      final msg = 'BPM 分析失败：$e';
      errorMessage.value = msg;
      status.value = MetronomeStatus.error;
      mode.value = MetronomeMode.off;
      _pendingModeAfterAnalysis = null;
      _restoreMuteIfNeeded();
      SmartDialog.showToast(msg);
    }
  }

  void cancelAnalysis() {
    if (!isSupported) return;
    _analysisSeq++;
    _pendingModeAfterAnalysis = null;
    _invokeQuiet('cancelAnalyze');
    if (status.value == MetronomeStatus.analyzing) {
      status.value = trackData.value != null
          ? MetronomeStatus.ready
          : MetronomeStatus.idle;
    }
  }

  Future<void> _applyActiveMode(MetronomeMode activeMode, BpmTrackData data) async {
    assert(activeMode != MetronomeMode.off);
    await _configureNativeTrack(data);
    _setOriginalAudioMuted(activeMode == MetronomeMode.metronomeOnly);
    await _invokeQuiet('setEnabled', {'enabled': true});
    await syncPlayback(forceSnap: true);
  }

  Future<void> _configureNativeTrack(BpmTrackData data) async {
    await _invokeQuiet('configureTrack', {
      'isSteady': data.isSteady,
      'bpm': data.customBpm,
      'phaseOffsetSec': data.customPhaseOffsetSec,
      'beatsSec': data.isSteady ? const <double>[] : data.beatsSec,
      'tempoMultiplier': data.tempoMultiplier,
      'timeSignature': timeSignature.value,
      'downbeatShift': data.downbeatShift,
      'volume': volume.value,
      'manualOffsetMs': manualOffsetMs.value,
    });
  }

  void _setOriginalAudioMuted(bool mute) {
    final player = _playerCtr.videoPlayerController;
    if (player == null) return;
    if (mute) {
      _mutedByMetronome = true;
      player.setProperty('mute', 'yes');
    } else if (_mutedByMetronome) {
      _mutedByMetronome = false;
      player.setProperty('mute', 'no');
    }
  }

  void _restoreMuteIfNeeded() {
    if (_mutedByMetronome) {
      _mutedByMetronome = false;
      _playerCtr.videoPlayerController?.setProperty('mute', 'no');
    }
  }

  /// Syncs playback state & timestamp to the native AudioTrack PLL clock.
  Future<void> syncPlayback({
    bool forceSnap = false,
    Duration? positionOverride,
  }) async {
    if (!isSupported) return;
    if (mode.value == MetronomeMode.off || status.value != MetronomeStatus.ready) {
      return;
    }
    final nowWallMs = DateTime.now().millisecondsSinceEpoch;
    if (!forceSnap && (nowWallMs - _lastPositionSyncWallMs) < 40) {
      return;
    }
    _lastPositionSyncWallMs = nowWallMs;

    final player = _playerCtr.videoPlayerController;
    if (player == null) return;

    final posMs =
        positionOverride?.inMilliseconds ??
        player.state.position.inMilliseconds;
    final playing =
        player.state.playing &&
        !_playerCtr.isBuffering.value &&
        !player.state.completed;
    final speed = _playerCtr.isLive ? 1.0 : _playerCtr.playbackSpeed;

    await _invokeQuiet('syncPlayback', {
      'positionMs': posMs,
      'speed': speed,
      'isPlaying': playing,
      'forceSnap': forceSnap,
    });
  }

  // --- Practice Calibration Actions ---

  Future<void> setTempoMultiplier(double mult) async {
    final data = trackData.value;
    if (data == null) return;
    data.tempoMultiplier = mult;
    trackData.refresh();
    _persistCurrentTrack();
    await _invokeQuiet('updateParams', {'tempoMultiplier': mult});
  }

  Future<void> nudgeBpm(double delta) async {
    final data = trackData.value;
    if (data == null || !data.isSteady) return;
    data.customBpm = (data.customBpm + delta).clamp(30.0, 300.0);
    data.customBpm = (data.customBpm * 10).round() / 10.0;
    trackData.refresh();
    _persistCurrentTrack();
    await _invokeQuiet('updateParams', {'bpm': data.customBpm});
  }

  Future<void> resetTrackEdits() async {
    final data = trackData.value;
    if (data == null) return;
    data
      ..tempoMultiplier = 1.0
      ..customBpm = data.bpm
      ..customPhaseOffsetSec = data.phaseOffsetSec
      ..downbeatShift = data.downbeatIndex;
    trackData.refresh();
    _persistCurrentTrack();
    await _configureNativeTrack(data);
    await syncPlayback(forceSnap: true);
  }

  /// Aligns Beat 1 (strong beat) precisely to the current video playback position.
  Future<void> alignCurrentBeatAsDownbeat() async {
    final data = trackData.value;
    final player = _playerCtr.videoPlayerController;
    if (data == null || player == null) return;

    final nowSec = player.state.position.inMilliseconds / 1000.0;
    if (data.isSteady) {
      final period = 60.0 / max(1.0, data.effectiveBpm);
      final newPhase = ((nowSec % period) + period) % period;
      final beatIndexAtNow = ((nowSec - newPhase) / period).round();
      final sig = max(1, timeSignature.value);
      data
        ..customPhaseOffsetSec = newPhase
        ..downbeatShift = ((beatIndexAtNow % sig) + sig) % sig;
      trackData.refresh();
      _persistCurrentTrack();
      await _invokeQuiet('updateParams', {
        'phaseOffsetSec': data.customPhaseOffsetSec,
        'downbeatShift': data.downbeatShift,
      });
    } else if (data.beatsSec.isNotEmpty) {
      // Find nearest beat to current position and make it Beat 1
      var bestIdx = 0;
      var bestDist = double.infinity;
      for (var i = 0; i < data.beatsSec.length; i++) {
        final d = (data.beatsSec[i] - nowSec).abs();
        if (d < bestDist) {
          bestDist = d;
          bestIdx = i;
        }
      }
      final sig = max(1, timeSignature.value);
      data.downbeatShift = bestIdx % sig;
      trackData.refresh();
      _persistCurrentTrack();
      await _invokeQuiet('updateParams', {'downbeatShift': data.downbeatShift});
    }
    await syncPlayback(forceSnap: true);
    SmartDialog.showToast('已将当前时刻对齐为第 1 拍');
  }

  Future<void> setTimeSignature(int sig) async {
    timeSignature.value = sig;
    GStorage.setting.put(SettingBoxKey.metronomeTimeSig, sig);
    await _invokeQuiet('updateParams', {'timeSignature': sig});
  }

  Future<void> setVolume(double vol) async {
    final clamped = vol.clamp(0.1, 1.4);
    volume.value = clamped;
    GStorage.setting.put(SettingBoxKey.metronomeVolume, clamped);
    await _invokeQuiet('updateParams', {'volume': clamped});
  }

  Future<void> setManualOffsetMs(double ms) async {
    final clamped = ms.clamp(-300.0, 300.0);
    manualOffsetMs.value = clamped;
    GStorage.setting.put(SettingBoxKey.metronomeOffsetMs, clamped);
    await _invokeQuiet('updateParams', {'manualOffsetMs': clamped});
  }

  void dispose() {
    if (!isSupported) return;
    _analysisSeq++;
    _pendingModeAfterAnalysis = null;
    _restoreMuteIfNeeded();
    _invokeQuiet('cancelAnalyze');
    _invokeQuiet('setEnabled', {'enabled': false});
    _invokeQuiet('clearTrack');
  }

  // --- Internal Helpers ---

  void _updateConfidenceWarning(BpmTrackData data) {
    if (data.confidence < 0.35) {
      warningMessage.value =
          '节奏特征较弱（置信度 ${(data.confidence * 100).round()}%），如拍点有偏差可用下方 ×2/÷2 或「对齐当前拍」校准';
    } else if (data.durationSec > warnDurationSec) {
      warningMessage.value = null;
    }
  }

  void _persistCurrentTrack() {
    final key = _currentTrackKey;
    final data = trackData.value;
    if (key != null && data != null) {
      _saveToCache(key, data);
    }
  }

  Map<String, dynamic> _readCacheMap() {
    try {
      final raw = GStorage.localCache.get(LocalCacheKey.metronomeBpmCache);
      if (raw is String && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) return decoded;
      }
    } catch (e) {
      if (kDebugMode) debugPrint('metronome cache read error: $e');
    }
    return <String, dynamic>{};
  }

  BpmTrackData? _loadFromCache(String key) {
    final map = _readCacheMap();
    final entry = map[key];
    if (entry is Map<String, dynamic>) {
      try {
        return BpmTrackData.fromJson(entry);
      } catch (_) {}
    }
    return null;
  }

  void _saveToCache(String key, BpmTrackData data) {
    try {
      final map = _readCacheMap()
        ..remove(key)
        ..[key] = data.toJson();
      while (map.length > _maxCacheEntries) {
        map.remove(map.keys.first);
      }
      GStorage.localCache.put(LocalCacheKey.metronomeBpmCache, jsonEncode(map));
    } catch (e) {
      if (kDebugMode) debugPrint('metronome cache write error: $e');
    }
  }

  Future<void> _invokeQuiet(String method, [Map<String, dynamic>? args]) async {
    try {
      await _channel.invokeMethod<void>(method, args);
    } catch (e) {
      if (kDebugMode) debugPrint('metronome $method failed: $e');
    }
  }
}
