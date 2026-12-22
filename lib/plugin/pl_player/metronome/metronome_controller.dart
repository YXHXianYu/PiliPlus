import 'dart:async';
import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:io' show Platform;
import 'dart:math' show max, min;

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;
import 'package:flutter/services.dart'
    show MethodCall, MethodChannel, PlatformException;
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
  final int firstActiveBeatIndex;
  final List<double> beatsSec;
  final double durationSec;
  final int analysisTimeMs;
  final int sourceSampleRate;

  // User-tuned overrides (persisted in local cache per track)
  double tempoMultiplier;
  double customBpm;
  double customPhaseOffsetSec;
  int downbeatShift;
  int barOriginOffset; // shifts Bar 1 numbering by whole bars

  BpmTrackData({
    required this.bpm,
    required this.phaseOffsetSec,
    required this.isSteady,
    required this.confidence,
    required this.downbeatIndex,
    this.firstActiveBeatIndex = 0,
    required this.beatsSec,
    required this.durationSec,
    required this.analysisTimeMs,
    this.sourceSampleRate = 0,
    this.tempoMultiplier = 1.0,
    double? customBpm,
    double? customPhaseOffsetSec,
    int? downbeatShift,
    this.barOriginOffset = 0,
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
    'firstActiveBeatIndex': firstActiveBeatIndex,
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
    'barOriginOffset': barOriginOffset,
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
      firstActiveBeatIndex: (map['firstActiveBeatIndex'] as num?)?.toInt() ?? 0,
      beatsSec: beats,
      durationSec: (map['durationSec'] as num?)?.toDouble() ?? 0.0,
      analysisTimeMs: (map['analysisTimeMs'] as num?)?.toInt() ?? 0,
      sourceSampleRate: (map['sourceSampleRate'] as num?)?.toInt() ?? 0,
      tempoMultiplier: (map['tempoMultiplier'] as num?)?.toDouble() ?? 1.0,
      customBpm: (map['customBpm'] as num?)?.toDouble() ?? bpm,
      customPhaseOffsetSec:
          (map['customPhaseOffsetSec'] as num?)?.toDouble() ?? phase,
      downbeatShift: (map['downbeatShift'] as num?)?.toInt() ?? downbeat,
      barOriginOffset: (map['barOriginOffset'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Manages Android-native BPM analysis, local Hive caching, bar-grid calculation,
/// libmpv sample-accurate AB bar-looping, and AudioTrack metronome playback.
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

  MetronomeController(this._playerCtr) {
    if (Platform.isAndroid) {
      _channel.setMethodCallHandler(_handleNativeCall);
    }
  }

  bool get isSupported => Platform.isAndroid;

  final Rx<MetronomeMode> mode = MetronomeMode.off.obs;
  final Rx<MetronomeStatus> status = MetronomeStatus.idle.obs;
  final RxnString errorMessage = RxnString();
  final RxnString warningMessage = RxnString();
  final Rxn<BpmTrackData> trackData = Rxn<BpmTrackData>();

  // Bar-loop & local practice cache state
  final RxInt currentBar = 1.obs;
  final RxBool loopEnabled = false.obs;
  final RxnInt loopStartBar = RxnInt();
  final RxnInt loopEndBar = RxnInt();
  final RxBool loopLeadIn = false.obs;
  final RxnDouble loopStartSec = RxnDouble();
  final RxnDouble loopEndSec = RxnDouble();
  final RxnInt pendingLoopABar = RxnInt();

  final RxBool isLocalPlayback = false.obs;
  final RxBool isCachingForPractice = false.obs;
  final RxDouble cacheProgress = 0.0.obs;
  final RxString cacheStatusText = ''.obs;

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
  int _cacheSeq = 0;
  bool _mutedByMetronome = false;
  int _lastPositionSyncWallMs = 0;
  int _lastSyncedPosMs = -1;
  MetronomeMode? _pendingModeAfterAnalysis;

  Future<void> _handleNativeCall(MethodCall call) async {
    if (call.method == 'onCacheProgress') {
      final args = call.arguments;
      if (args is Map) {
        final key = args['cacheKey'] as String?;
        if (key != null && key != _currentTrackKey) return;
        final dl = (args['downloadedBytes'] as num?)?.toDouble() ?? 0.0;
        final total = (args['totalBytes'] as num?)?.toDouble() ?? 0.0;
        final dlMb = (dl / (1024 * 1024)).toStringAsFixed(1);
        if (total > 0) {
          cacheProgress.value = (dl / total).clamp(0.0, 1.0);
          final totMb = (total / (1024 * 1024)).toStringAsFixed(1);
          cacheStatusText.value = '$dlMb / $totMb MB';
        } else {
          cacheProgress.value = -1.0;
          cacheStatusText.value = '$dlMb MB';
        }
      }
    }
  }

  int get beatsPerBar => timeSignature.value > 0 ? timeSignature.value : 4;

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
    _cacheSeq++;
    _pendingModeAfterAnalysis = null;
    _lastSyncedPosMs = -1;
    _invokeQuiet('cancelAnalyze');
    _invokeQuiet('cancelPracticeCache');
    _invokeQuiet('clearTrack');
    _restoreMuteIfNeeded();
    clearLoop(showToast: false);

    mode.value = MetronomeMode.off;
    errorMessage.value = null;
    warningMessage.value = null;
    currentBar.value = 1;
    isLocalPlayback.value = _playerCtr.isFileSource;
    isCachingForPractice.value = false;
    cacheProgress.value = 0.0;
    cacheStatusText.value = '';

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

    final guardErr = _validateCurrentSource();
    if (guardErr != null) {
      errorMessage.value = guardErr;
      status.value = MetronomeStatus.error;
      mode.value = MetronomeMode.off;
      _restoreMuteIfNeeded();
      SmartDialog.showToast(guardErr);
      return;
    }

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
        _updateCurrentBarFromPosition();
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
        'cacheKey': key,
      });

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
        firstActiveBeatIndex:
            (res['firstActiveBeatIndex'] as num?)?.toInt() ?? 0,
        beatsSec: beatsList,
        durationSec: (res['durationSec'] as num?)?.toDouble() ?? durSec,
        analysisTimeMs: (res['analysisTimeMs'] as num?)?.toInt() ?? 0,
        sourceSampleRate: (res['sourceSampleRate'] as num?)?.toInt() ?? 0,
      );

      trackData.value = data;
      status.value = MetronomeStatus.ready;
      errorMessage.value = null;
      _updateConfidenceWarning(data);
      _updateCurrentBarFromPosition();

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

  Future<void> _applyActiveMode(
    MetronomeMode activeMode,
    BpmTrackData data,
  ) async {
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

  /// Syncs playback state & timestamp to the native AudioTrack PLL clock
  /// and keeps the live [currentBar] display updated.
  Future<void> syncPlayback({
    bool forceSnap = false,
    Duration? positionOverride,
  }) async {
    if (!isSupported) return;
    final player = _playerCtr.videoPlayerController;
    if (player == null) return;

    final posMs =
        positionOverride?.inMilliseconds ??
        player.state.position.inMilliseconds;

    final data = trackData.value;
    if (data != null && status.value == MetronomeStatus.ready) {
      final b = barNumberAt(data, posMs / 1000.0);
      if (currentBar.value != b) {
        currentBar.value = b;
      }
    }

    if (mode.value == MetronomeMode.off ||
        status.value != MetronomeStatus.ready) {
      _lastSyncedPosMs = posMs;
      return;
    }

    // Detect sudden backward jump (e.g. mpv native AB-loop wrap B -> A)
    // and force immediate snap bypassing the 40ms throttle!
    final wrappedBack = _lastSyncedPosMs >= 0 && posMs < _lastSyncedPosMs - 40;
    final snap = forceSnap || wrappedBack;

    final nowWallMs = DateTime.now().millisecondsSinceEpoch;
    if (!snap && (nowWallMs - _lastPositionSyncWallMs) < 40) {
      return;
    }
    _lastPositionSyncWallMs = nowWallMs;
    _lastSyncedPosMs = posMs;

    final playing =
        player.state.playing &&
        !_playerCtr.isBuffering.value &&
        !player.state.completed;
    final speed = _playerCtr.isLive ? 1.0 : _playerCtr.playbackSpeed;

    await _invokeQuiet('syncPlayback', {
      'positionMs': posMs,
      'speed': speed,
      'isPlaying': playing,
      'forceSnap': snap,
    });
  }

  // --- Bar Grid Math & Native mpv AB Bar-Loop ---

  List<double> _scaledVariableBeats(BpmTrackData data) {
    final raw = data.beatsSec;
    final m = data.tempoMultiplier;
    if (raw.isEmpty || (m - 1.0).abs() < 1e-3) return raw;
    if (m > 1.5) {
      final out = List<double>.filled(raw.length * 2 - 1, 0.0);
      for (var i = 0; i < raw.length; i++) {
        out[i * 2] = raw[i];
        if (i + 1 < raw.length) {
          out[i * 2 + 1] = 0.5 * (raw[i] + raw[i + 1]);
        }
      }
      return out;
    }
    if (m < 0.75) {
      final cnt = (raw.length + 1) ~/ 2;
      return List<double>.generate(cnt, (i) => raw[i * 2]);
    }
    return raw;
  }

  int _bar1BeatIndex(BpmTrackData data) {
    final bpb = beatsPerBar;
    final dbMod = ((data.downbeatShift % bpb) + bpb) % bpb;
    // Scale firstActiveBeatIndex if user toggled 0.5x/2x
    final scaledFirst = (data.firstActiveBeatIndex * data.tempoMultiplier)
        .round()
        .clamp(0, 100000);
    // Find downbeat index closest to scaledFirst (snapping forward/nearest)
    final rem = ((scaledFirst - dbMod) % bpb + bpb) % bpb;
    final baseDownbeat = rem <= bpb / 2
        ? scaledFirst - rem
        : scaledFirst + (bpb - rem);
    return baseDownbeat + data.barOriginOffset * bpb;
  }

  double _beatIndexToSec(BpmTrackData data, int beatIdx) {
    if (data.isSteady) {
      final period = 60.0 / max(1.0, data.effectiveBpm);
      return data.customPhaseOffsetSec + beatIdx * period;
    }
    final beats = _scaledVariableBeats(data);
    if (beats.isEmpty) return 0.0;
    if (beatIdx >= 0 && beatIdx < beats.length) {
      return beats[beatIdx];
    }
    final fallbackPeriod = 60.0 / max(1.0, data.effectiveBpm);
    if (beatIdx < 0) {
      return beats.first + beatIdx * fallbackPeriod;
    }
    return beats.last + (beatIdx - (beats.length - 1)) * fallbackPeriod;
  }

  double _secToBeatFloat(BpmTrackData data, double tSec) {
    if (data.isSteady) {
      final period = 60.0 / max(1.0, data.effectiveBpm);
      return (tSec - data.customPhaseOffsetSec) / period;
    }
    final beats = _scaledVariableBeats(data);
    if (beats.isEmpty) return 0.0;
    if (tSec <= beats.first) {
      final p = 60.0 / max(1.0, data.effectiveBpm);
      return (tSec - beats.first) / p;
    }
    if (tSec >= beats.last) {
      final p = 60.0 / max(1.0, data.effectiveBpm);
      return (beats.length - 1) + (tSec - beats.last) / p;
    }
    var lo = 0;
    var hi = beats.length - 1;
    while (lo + 1 < hi) {
      final mid = (lo + hi) >> 1;
      if (beats[mid] <= tSec) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    final span = max(1e-4, beats[hi] - beats[lo]);
    return lo + (tSec - beats[lo]) / span;
  }

  /// Exact start timestamp (in seconds) of 1-based [barNumber].
  double barStartSec(BpmTrackData data, int barNumber) {
    final beatIdx = _bar1BeatIndex(data) + (barNumber - 1) * beatsPerBar;
    final dur = _effectiveDurationSec(data);
    return _beatIndexToSec(data, beatIdx).clamp(0.0, dur);
  }

  /// 1-based bar number containing [tSec].
  int barNumberAt(BpmTrackData data, double tSec) {
    final beatF = _secToBeatFloat(data, tSec);
    // Slight +15ms tolerance so being 5ms before Beat 1 already counts as that bar
    final bpb = beatsPerBar;
    final relBeats = beatF - _bar1BeatIndex(data) + 0.04;
    return (relBeats / bpb).floor() + 1;
  }

  double _effectiveDurationSec(BpmTrackData data) {
    final playerDur = _playerCtr.durationInMilliseconds / 1000.0;
    if (playerDur > 0) return playerDur;
    return data.durationSec > 0 ? data.durationSec : 300.0;
  }

  void _updateCurrentBarFromPosition() {
    final data = trackData.value;
    final player = _playerCtr.videoPlayerController;
    if (data == null || player == null) return;
    currentBar.value = barNumberAt(
      data,
      player.state.position.inMilliseconds / 1000.0,
    );
  }

  /// Quickly loops [count] bars starting at current bar (or the previous [count] bars
  /// when [previous] is true, ideal when reacting right after a tricky drum fill).
  Future<void> quickLoopBars(int count, {bool previous = false}) async {
    if (!isSupported) return;
    if (trackData.value == null || status.value != MetronomeStatus.ready) {
      await analyzeCurrentTrack(force: false);
      if (trackData.value == null || status.value != MetronomeStatus.ready) {
        return;
      }
    }
    final data = trackData.value!;
    final player = _playerCtr.videoPlayerController;
    if (player == null) return;

    final nowSec = player.state.position.inMilliseconds / 1000.0;
    final cur = barNumberAt(data, nowSec);
    final int startBar;
    final int endBar;
    if (previous) {
      // Loop the [count] bars that just finished (or ending at cur - 1 / cur)
      final beatInBar =
          _secToBeatFloat(data, nowSec) -
          (_bar1BeatIndex(data) + (cur - 1) * beatsPerBar);
      // If we are still in the first half of [cur], loop ends at [cur - 1]
      endBar = beatInBar < beatsPerBar * 0.45 ? cur - 1 : cur;
      startBar = endBar - count + 1;
    } else {
      startBar = cur;
      endBar = cur + count - 1;
    }
    await setBarLoop(startBar, endBar, seekToStart: true);
  }

  /// Marks Point A at the current bar's Beat 1.
  Future<void> markLoopA() async {
    final data = trackData.value;
    final player = _playerCtr.videoPlayerController;
    if (data == null || player == null) return;
    final cur = barNumberAt(data, player.state.position.inMilliseconds / 1000.0);
    pendingLoopABar.value = cur;
    if (loopEnabled.value && loopEndBar.value != null && cur <= loopEndBar.value!) {
      await setBarLoop(cur, loopEndBar.value!, seekToStart: false);
    } else {
      SmartDialog.showToast('已标记起点 A：第 $cur 小节，请继续播放后点击「设 B 点」');
    }
  }

  /// Marks Point B at the current bar's end and immediately activates the bar loop.
  Future<void> markLoopB() async {
    final data = trackData.value;
    final player = _playerCtr.videoPlayerController;
    if (data == null || player == null) return;
    final cur = barNumberAt(data, player.state.position.inMilliseconds / 1000.0);
    final a = pendingLoopABar.value ?? loopStartBar.value;
    if (a == null) {
      SmartDialog.showToast('请先点击「设 A 点」标记起始小节');
      return;
    }
    final start = min(a, cur);
    final end = max(a, cur);
    pendingLoopABar.value = null;
    await setBarLoop(start, end, seekToStart: true);
  }

  /// Downloads current online video+audio DASH streams into temporary local
  /// `practice_cache` (LRU, max 150 MB) and swaps libmpv in-place to local files
  /// so AB bar-looping runs with ZERO CDN buffering.
  Future<bool> ensureLocalPlaybackForLoop({Duration? jumpToPos}) async {
    if (!isSupported) return false;
    if (isLocalPlayback.value || _playerCtr.isFileSource) {
      isLocalPlayback.value = true;
      return true;
    }
    if (isCachingForPractice.value) {
      SmartDialog.showToast('正在本地缓存练习视频，请稍候...');
      return false;
    }

    final guardErr = _validateCurrentSource();
    if (guardErr != null) {
      SmartDialog.showToast(guardErr);
      return false;
    }

    final key = _computeTrackKey();
    if (key == null) return false;

    final ds = _playerCtr.dataSource;
    final durSec = _playerCtr.durationInMilliseconds / 1000.0;
    final seq = ++_cacheSeq;
    isCachingForPractice.value = true;
    cacheProgress.value = 0.0;
    cacheStatusText.value = '准备下载...';

    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'cacheForPractice',
        {
          'cacheKey': key,
          'videoUrl': ds.videoSource,
          'audioUrl': ds.audioSource,
          'headers': <String, String>{
            'User-Agent': BrowserUa.pc,
            'Referer': HttpString.baseUrl,
          },
          'durationSec': durSec,
        },
      );

      if (seq != _cacheSeq || key != _currentTrackKey) return false;
      if (res == null) {
        SmartDialog.showToast('本地缓存返回空结果');
        return false;
      }

      final videoPath = res['videoPath'] as String?;
      final audioPath = res['audioPath'] as String?;
      final fromCache = res['fromCache'] as bool? ?? false;
      if (videoPath == null || videoPath.isEmpty) {
        SmartDialog.showToast('本地缓存路径无效');
        return false;
      }

      final switched = await _playerCtr.switchToLocalPracticeFiles(
        videoPath: videoPath,
        audioPath: audioPath,
        startAt: jumpToPos,
      );
      if (!switched || seq != _cacheSeq || key != _currentTrackKey) {
        return false;
      }

      isLocalPlayback.value = true;
      // Re-apply mute if user is in Metronome Only mode
      _setOriginalAudioMuted(mode.value == MetronomeMode.metronomeOnly);
      if (!fromCache) {
        final mb = ((res['totalBytes'] as num?)?.toDouble() ?? 0) /
            (1024 * 1024);
        SmartDialog.showToast('已切换本地缓存（${mb.toStringAsFixed(1)} MB），循环零加载');
      }
      return true;
    } on PlatformException catch (e) {
      if (seq != _cacheSeq) return false;
      if (e.code != 'CANCELLED') {
        SmartDialog.showToast(e.message ?? '本地缓存失败 (${e.code})');
      }
      return false;
    } catch (e) {
      if (seq != _cacheSeq) return false;
      SmartDialog.showToast('本地缓存失败：$e');
      return false;
    } finally {
      if (seq == _cacheSeq) {
        isCachingForPractice.value = false;
        cacheProgress.value = 0.0;
        cacheStatusText.value = '';
      }
    }
  }

  void cancelPracticeCache() {
    if (!isSupported) return;
    _cacheSeq++;
    _invokeQuiet('cancelPracticeCache');
    isCachingForPractice.value = false;
    cacheProgress.value = 0.0;
    cacheStatusText.value = '';
  }

  /// Applies a sample-accurate libmpv AB loop aligned to [startBar]..[endBar] (inclusive).
  /// Automatically caches online streams to local temporary files first for zero-buffering wraps.
  Future<void> setBarLoop(
    int startBar,
    int endBar, {
    bool seekToStart = true,
  }) async {
    final data = trackData.value;
    final player = _playerCtr.videoPlayerController;
    if (data == null || player == null) return;

    final sBar = min(startBar, endBar);
    final eBar = max(startBar, endBar);
    final dur = _effectiveDurationSec(data);

    // Optional 1-bar pre-roll lead-in before startBar
    final effStartBar = loopLeadIn.value ? sBar - 1 : sBar;
    var aSec = barStartSec(data, effStartBar);
    var bSec = barStartSec(data, eBar + 1);

    // Clamp safely within valid media range
    if (bSec <= aSec + 0.15) {
      bSec = min(dur, aSec + max(0.5, beatsPerBar * 60.0 / max(1.0, data.effectiveBpm)));
    }
    if (aSec >= dur - 0.1) {
      SmartDialog.showToast('所选小节超出音频时长范围');
      return;
    }

    // Automatically ensure local file playback so B -> A wraps never trigger Bilibili CDN reload
    final wasAlreadyLocal = isLocalPlayback.value || _playerCtr.isFileSource;
    if (!wasAlreadyLocal) {
      final ok = await ensureLocalPlaybackForLoop(
        jumpToPos: Duration(milliseconds: (aSec * 1000).round()),
      );
      if (!ok) return;
    }

    final activePlayer = _playerCtr.videoPlayerController;
    if (activePlayer == null) return;

    loopStartBar.value = sBar;
    loopEndBar.value = eBar;
    loopStartSec.value = aSec;
    loopEndSec.value = bSec;
    loopEnabled.value = true;
    pendingLoopABar.value = null;

    // Prioritize audio-exact seamless looping: drop stale video frames on wrap if needed
    activePlayer
      ..setProperty('hr-seek', 'yes')
      ..setProperty('hr-seek-framedrop', 'yes')
      ..setProperty('ab-loop-a', aSec.toStringAsFixed(4))
      ..setProperty('ab-loop-b', bSec.toStringAsFixed(4));

    final curSec = activePlayer.state.position.inMilliseconds / 1000.0;
    if (wasAlreadyLocal &&
        (seekToStart || curSec < aSec - 0.05 || curSec >= bSec)) {
      await _playerCtr.seekTo(Duration(milliseconds: (aSec * 1000).round()));
    } else {
      await syncPlayback(
        forceSnap: true,
        positionOverride: Duration(milliseconds: (aSec * 1000).round()),
      );
    }

    final barCnt = eBar - sBar + 1;
    final leadText = loopLeadIn.value ? '（含第 ${sBar - 1} 小节预备）' : '';
    SmartDialog.showToast('循环第 $sBar ~ $eBar 小节（$barCnt 小节）$leadText');
  }

  Future<void> shiftLoopBars(int deltaBars) async {
    if (!loopEnabled.value ||
        loopStartBar.value == null ||
        loopEndBar.value == null) {
      return;
    }
    await setBarLoop(
      loopStartBar.value! + deltaBars,
      loopEndBar.value! + deltaBars,
      seekToStart: true,
    );
  }

  Future<void> adjustLoopStart(int delta) async {
    if (!loopEnabled.value ||
        loopStartBar.value == null ||
        loopEndBar.value == null) {
      return;
    }
    final nextStart = min(loopEndBar.value!, loopStartBar.value! + delta);
    await setBarLoop(nextStart, loopEndBar.value!, seekToStart: true);
  }

  Future<void> adjustLoopEnd(int delta) async {
    if (!loopEnabled.value ||
        loopStartBar.value == null ||
        loopEndBar.value == null) {
      return;
    }
    final nextEnd = max(loopStartBar.value!, loopEndBar.value! + delta);
    await setBarLoop(loopStartBar.value!, nextEnd, seekToStart: false);
  }

  Future<void> toggleLoopLeadIn(bool enabled) async {
    loopLeadIn.value = enabled;
    if (loopEnabled.value &&
        loopStartBar.value != null &&
        loopEndBar.value != null) {
      await setBarLoop(
        loopStartBar.value!,
        loopEndBar.value!,
        seekToStart: true,
      );
    }
  }

  Future<void> jumpToLoopStart() async {
    final aSec = loopStartSec.value;
    if (!loopEnabled.value || aSec == null) return;
    await _playerCtr.seekTo(Duration(milliseconds: (aSec * 1000).round()));
  }

  void clearLoop({bool showToast = false}) {
    final player = _playerCtr.videoPlayerController;
    if (player != null && (loopEnabled.value || loopStartSec.value != null)) {
      player
        ..setProperty('ab-loop-a', 'no')
        ..setProperty('ab-loop-b', 'no');
    }
    loopEnabled.value = false;
    loopStartBar.value = null;
    loopEndBar.value = null;
    loopStartSec.value = null;
    loopEndSec.value = null;
    pendingLoopABar.value = null;
    if (showToast) {
      SmartDialog.showToast('已关闭小节循环');
    }
  }

  Future<void> _reapplyActiveLoopIfNeeded() async {
    if (loopEnabled.value &&
        loopStartBar.value != null &&
        loopEndBar.value != null) {
      await setBarLoop(
        loopStartBar.value!,
        loopEndBar.value!,
        seekToStart: false,
      );
    }
  }

  /// Sets the currently playing bar as Bar 1 (re-indexes bar numbers to match a score).
  void setCurrentBarAsBarOne() {
    final data = trackData.value;
    final player = _playerCtr.videoPlayerController;
    if (data == null || player == null) return;

    final cur = barNumberAt(data, player.state.position.inMilliseconds / 1000.0);
    final shift = cur - 1;
    if (shift == 0) {
      SmartDialog.showToast('当前已是第 1 小节');
      return;
    }
    data.barOriginOffset += shift;
    if (loopStartBar.value != null) loopStartBar.value = loopStartBar.value! - shift;
    if (loopEndBar.value != null) loopEndBar.value = loopEndBar.value! - shift;
    if (pendingLoopABar.value != null) {
      pendingLoopABar.value = pendingLoopABar.value! - shift;
    }
    currentBar.value = 1;
    trackData.refresh();
    _persistCurrentTrack();
    SmartDialog.showToast('已将当前小节设为第 1 小节');
  }

  // --- Practice Calibration Actions ---

  Future<void> setTempoMultiplier(double mult) async {
    final data = trackData.value;
    if (data == null) return;
    data.tempoMultiplier = mult;
    trackData.refresh();
    _persistCurrentTrack();
    await _invokeQuiet('updateParams', {'tempoMultiplier': mult});
    _updateCurrentBarFromPosition();
    await _reapplyActiveLoopIfNeeded();
  }

  Future<void> nudgeBpm(double delta) async {
    final data = trackData.value;
    if (data == null || !data.isSteady) return;
    data.customBpm = (data.customBpm + delta).clamp(30.0, 300.0);
    data.customBpm = (data.customBpm * 10).round() / 10.0;
    trackData.refresh();
    _persistCurrentTrack();
    await _invokeQuiet('updateParams', {'bpm': data.customBpm});
    await _reapplyActiveLoopIfNeeded();
  }

  Future<void> resetTrackEdits() async {
    final data = trackData.value;
    if (data == null) return;
    data
      ..tempoMultiplier = 1.0
      ..customBpm = data.bpm
      ..customPhaseOffsetSec = data.phaseOffsetSec
      ..downbeatShift = data.downbeatIndex
      ..barOriginOffset = 0;
    trackData.refresh();
    _persistCurrentTrack();
    await _configureNativeTrack(data);
    await syncPlayback(forceSnap: true);
    _updateCurrentBarFromPosition();
    await _reapplyActiveLoopIfNeeded();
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
    _updateCurrentBarFromPosition();
    await _reapplyActiveLoopIfNeeded();
    SmartDialog.showToast('已将当前时刻对齐为第 1 拍');
  }

  Future<void> setTimeSignature(int sig) async {
    timeSignature.value = sig;
    GStorage.setting.put(SettingBoxKey.metronomeTimeSig, sig);
    await _invokeQuiet('updateParams', {'timeSignature': sig});
    _updateCurrentBarFromPosition();
    await _reapplyActiveLoopIfNeeded();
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
    _cacheSeq++;
    _pendingModeAfterAnalysis = null;
    clearLoop(showToast: false);
    _restoreMuteIfNeeded();
    _channel.setMethodCallHandler(null);
    _invokeQuiet('cancelAnalyze');
    _invokeQuiet('cancelPracticeCache');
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
