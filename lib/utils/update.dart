import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/build_config.dart';
import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/http/api.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/services.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

class _ReleaseAsset {
  const _ReleaseAsset({
    required this.name,
    required this.url,
    required this.size,
  });

  final String name;
  final String url;
  final int size;
}

enum _DownloadPhase {
  downloading,
  completed,
  needsPermission,
  failed,
}

class _DownloadState {
  const _DownloadState({
    required this.phase,
    this.received = 0,
    this.total = 0,
    this.speedBytesPerSec = 0,
    this.apkPath,
    this.errorMessage,
  });

  final _DownloadPhase phase;
  final int received;
  final int total;
  final double speedBytesPerSec;
  final String? apkPath;
  final String? errorMessage;

  double? get progress =>
      total > 0 ? (received / total).clamp(0.0, 1.0) : null;
}

abstract final class Update {
  static const _channel = MethodChannel('com.example.piliplus/updater');
  static const defaultMirrorPrefix = 'https://ghfast.top/';

  static final _metaRegex = RegExp(r'<!--\s*pili-meta:\s*([^>]+?)-->');
  static final _codeRegex = RegExp(r'code=(\d+)', caseSensitive: false);
  static final _hashRegex = RegExp(
    r'hash=([0-9a-fA-F]{7,40})',
    caseSensitive: false,
  );

  static bool _isChecking = false;

  static String get _savedMirrorPrefix =>
      (GStorage.setting.get(
                SettingBoxKey.updateMirrorPrefix,
                defaultValue: '',
              )
              as String?) ??
          '';

  static Future<void> _saveMirrorPrefix(String prefix) =>
      GStorage.setting.put(SettingBoxKey.updateMirrorPrefix, prefix.trim());

  static String _applyMirror(String url, String prefix) {
    final trimmed = prefix.trim();
    if (trimmed.isEmpty) return url;
    final normalized = trimmed.endsWith('/') ? trimmed : '$trimmed/';
    if (!normalized.startsWith('http://') &&
        !normalized.startsWith('https://')) {
      return 'https://$normalized$url';
    }
    return '$normalized$url';
  }

  static Dio _createDio({
    Duration receiveTimeout = const Duration(seconds: 20),
  }) {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: receiveTimeout,
        followRedirects: true,
        maxRedirects: 8,
        headers: {
          'user-agent': 'PiliPlus/${BuildConfig.versionName}',
        },
      ),
    );
    if (Pref.enableSystemProxy) {
      final host = Pref.systemProxyHost;
      final port = int.tryParse(Pref.systemProxyPort);
      if (port != null && host.isNotEmpty) {
        dio.httpClientAdapter = IOHttpClientAdapter(
          createHttpClient: () => HttpClient()
            ..idleTimeout = const Duration(seconds: 15)
            ..findProxy = ((_) => 'PROXY $host:$port')
            ..badCertificateCallback = (cert, h, p) => true,
        );
      }
    }
    return dio;
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const kb = 1024.0;
    const mb = kb * 1024.0;
    if (bytes >= mb) {
      return '${(bytes / mb).toStringAsFixed(1)} MB';
    }
    if (bytes >= kb) {
      return '${(bytes / kb).toStringAsFixed(0)} KB';
    }
    return '$bytes B';
  }

  static String _cleanReleaseBody(String raw) {
    return raw.replaceAll(_metaRegex, '').trim();
  }

  static bool _isNewerRelease(Map<String, dynamic> data) {
    final body = (data['body'] as String?) ?? '';
    final targetCommit = ((data['target_commitish'] as String?) ?? '').trim();
    final localHash = BuildConfig.commitHash.trim().toLowerCase();
    final hasLocalHash = localHash.length >= 7 && localHash != 'n/a';

    final metaMatch = _metaRegex.firstMatch(body);
    final metaSection = metaMatch?.group(1) ?? body;

    final remoteHashMatch = _hashRegex.firstMatch(metaSection);
    final remoteHash = remoteHashMatch?.group(1)?.toLowerCase();
    if (remoteHash != null && hasLocalHash) {
      if (localHash.startsWith(remoteHash) ||
          remoteHash.startsWith(localHash)) {
        return false;
      }
    }

    final remoteCodeMatch = _codeRegex.firstMatch(metaSection);
    final remoteCode = remoteCodeMatch != null
        ? int.tryParse(remoteCodeMatch.group(1)!)
        : null;
    if (remoteCode != null && BuildConfig.versionCode > 1) {
      return remoteCode > BuildConfig.versionCode;
    }

    if (hasLocalHash) {
      final lowerTarget = targetCommit.toLowerCase();
      if (lowerTarget.length >= 7 &&
          (localHash.startsWith(lowerTarget) ||
              lowerTarget.startsWith(localHash))) {
        return false;
      }
      final shortHash = localHash.substring(0, 7);
      if (body.toLowerCase().contains(shortHash)) {
        return false;
      }
    }

    if (BuildConfig.buildTime <= 0) {
      return true;
    }

    final rawTime =
        (data['published_at'] as String?) ?? (data['created_at'] as String?);
    if (rawTime == null || rawTime.isEmpty) {
      return false;
    }
    final latestSec =
        DateTime.parse(rawTime).millisecondsSinceEpoch ~/ 1000;
    // Allow 5-minute grace window between local buildTime and release upload.
    return latestSec > BuildConfig.buildTime + 300;
  }

  static Future<_ReleaseAsset?> _resolveAndroidAsset(
    Map<String, dynamic> data,
  ) async {
    final rawAssets = data['assets'];
    if (rawAssets is! List || rawAssets.isEmpty) return null;

    final apkAssets = <_ReleaseAsset>[];
    for (final item in rawAssets) {
      if (item is! Map) continue;
      final name = (item['name'] as String?) ?? '';
      final url = (item['browser_download_url'] as String?) ?? '';
      final size = (item['size'] as num?)?.toInt() ?? 0;
      if (name.toLowerCase().endsWith('.apk') && url.isNotEmpty) {
        apkAssets.add(_ReleaseAsset(name: name, url: url, size: size));
      }
    }
    if (apkAssets.isEmpty) return null;

    try {
      final androidInfo = await DeviceInfoPlugin().androidInfo;
      for (final abi in androidInfo.supportedAbis) {
        for (final asset in apkAssets) {
          if (asset.name.contains(abi)) {
            return asset;
          }
        }
      }
    } catch (_) {}

    return apkAssets.first;
  }

  static Future<void> _cleanupOldApks({String? keepFileName}) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('cleanupOldApks', {
        'keepFileName': ?keepFileName,
      });
    } catch (_) {}
  }

  // 检查更新
  static Future<void> checkUpdate([bool isAuto = true]) async {
    if (kDebugMode && isAuto) return;
    if (_isChecking) return;
    _isChecking = true;

    if (!isAuto) {
      SmartDialog.showLoading(msg: '正在检查更新...');
    }

    final dio = _createDio(receiveTimeout: const Duration(seconds: 15));
    try {
      final res = await dio.get(
        Api.latestApp,
        options: Options(
          headers: const {'Accept': 'application/vnd.github+json'},
        ),
      );
      if (!isAuto) {
        SmartDialog.dismiss(status: SmartStatus.loading);
      }

      Map<String, dynamic>? data;
      if (res.data is Map) {
        data = Map<String, dynamic>.from(res.data as Map);
      } else if (res.data is List && (res.data as List).isNotEmpty) {
        final first = (res.data as List).first;
        if (first is Map) {
          data = Map<String, dynamic>.from(first);
        }
      }

      if (data == null || data['tag_name'] == null) {
        if (!isAuto) {
          SmartDialog.showToast('检查更新失败，GitHub 接口未返回有效数据');
        }
        return;
      }

      if (!_isNewerRelease(data)) {
        if (isAuto) {
          unawaited(_cleanupOldApks());
        } else {
          SmartDialog.showToast('已是最新版本 (${BuildConfig.versionName})');
        }
        return;
      }

      final androidAsset =
          Platform.isAndroid ? await _resolveAndroidAsset(data) : null;

      _showUpdateDialog(
        data: data,
        isAuto: isAuto,
        androidAsset: androidAsset,
      );
    } catch (e) {
      if (!isAuto) {
        SmartDialog.dismiss(status: SmartStatus.loading);
        SmartDialog.showToast('检查更新失败，请检查网络或代理设置');
      }
      if (kDebugMode) debugPrint('failed to check update: $e');
    } finally {
      dio.close();
      _isChecking = false;
    }
  }

  static void _showUpdateDialog({
    required Map<String, dynamic> data,
    required bool isAuto,
    required _ReleaseAsset? androidAsset,
  }) {
    final tagName = (data['tag_name'] as String?) ?? '';
    final cleanBody = _cleanReleaseBody((data['body'] as String?) ?? '');
    String savedPrefix = _savedMirrorPrefix;
    bool useMirror = savedPrefix.isNotEmpty;
    String mirrorPrefix =
        savedPrefix.isNotEmpty ? savedPrefix : defaultMirrorPrefix;

    SmartDialog.show(
      animationType: SmartAnimationType.centerFade_otherSlide,
      builder: (context) {
        final colorScheme = ColorScheme.of(context);
        return StatefulBuilder(
          builder: (context, setState) {
            final activePrefix = useMirror ? mirrorPrefix : '';

            Future<void> editMirrorPrefix() async {
              final controller = TextEditingController(text: mirrorPrefix);
              final updated = await showDialog<String>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: const Text('自定义镜像加速前缀'),
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '下载时会拼接为「前缀 + GitHub 原始直链」：',
                        style: TextStyle(fontSize: 12),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: controller,
                        autofocus: true,
                        decoration: const InputDecoration(
                          hintText: defaultMirrorPrefix,
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                    ],
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.of(ctx).pop(),
                      child: const Text('取消'),
                    ),
                    TextButton(
                      onPressed: () =>
                          Navigator.of(ctx).pop(defaultMirrorPrefix),
                      child: const Text('恢复默认'),
                    ),
                    TextButton(
                      onPressed: () =>
                          Navigator.of(ctx).pop(controller.text.trim()),
                      child: const Text('确定'),
                    ),
                  ],
                ),
              );
              controller.dispose();
              if (updated != null && updated.isNotEmpty) {
                setState(() {
                  mirrorPrefix = updated;
                  useMirror = true;
                });
                unawaited(_saveMirrorPrefix(updated));
              }
            }

            Widget desktopDownloadBtn(String text, {String? ext}) => TextButton(
              onPressed: () => onDownload(data, ext: ext),
              child: Text(text),
            );

            return AlertDialog(
              title: const Text('🎉 发现新版本'),
              content: SizedBox(
                width: 320,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          tagName,
                          style: const TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (androidAsset != null && androidAsset.size > 0)
                          Text(
                            _formatBytes(androidAsset.size),
                            style: TextStyle(
                              fontSize: 12,
                              color: colorScheme.outline,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '当前版本：${BuildConfig.versionName}+${BuildConfig.versionCode}',
                      style: TextStyle(
                        fontSize: 12,
                        color: colorScheme.outline,
                      ),
                    ),
                    const SizedBox(height: 10),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 210),
                      child: SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              cleanBody.isEmpty ? '暂无更新说明' : cleanBody,
                              style: const TextStyle(fontSize: 13.5),
                            ),
                            const SizedBox(height: 6),
                            TextButton(
                              style: TextButton.styleFrom(
                                padding: EdgeInsets.zero,
                                minimumSize: const Size(0, 32),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: () => PageUtils.launchURL(
                                '${Constants.sourceCodeUrl}/commits/main',
                              ),
                              child: Text(
                                '点此查看完整提交记录',
                                style: TextStyle(color: colorScheme.primary),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (Platform.isAndroid && androidAsset != null) ...[
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          ChoiceChip(
                            label: const Text(
                              '直连 GitHub',
                              style: TextStyle(fontSize: 12),
                            ),
                            selected: !useMirror,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) {
                              setState(() => useMirror = false);
                              unawaited(_saveMirrorPrefix(''));
                            },
                          ),
                          const SizedBox(width: 8),
                          ChoiceChip(
                            label: const Text(
                              '镜像加速',
                              style: TextStyle(fontSize: 12),
                            ),
                            selected: useMirror,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) {
                              setState(() => useMirror = true);
                              unawaited(_saveMirrorPrefix(mirrorPrefix));
                            },
                          ),
                          if (useMirror)
                            IconButton(
                              tooltip: '自定义镜像前缀',
                              icon: const Icon(Icons.edit_outlined, size: 18),
                              visualDensity: VisualDensity.compact,
                              onPressed: editMirrorPrefix,
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              actions: [
                if (isAuto)
                  TextButton(
                    onPressed: () {
                      SmartDialog.dismiss();
                      GStorage.setting.put(SettingBoxKey.autoUpdate, false);
                    },
                    child: Text(
                      '不再提醒',
                      style: TextStyle(color: colorScheme.outline),
                    ),
                  ),
                TextButton(
                  onPressed: SmartDialog.dismiss,
                  child: Text(
                    '取消',
                    style: TextStyle(color: colorScheme.outline),
                  ),
                ),
                if (Platform.isAndroid && androidAsset != null) ...[
                  TextButton(
                    onPressed: () {
                      SmartDialog.dismiss();
                      final directUrl =
                          _applyMirror(androidAsset.url, activePrefix);
                      PageUtils.launchURL(directUrl);
                    },
                    child: const Text('浏览器直链'),
                  ),
                  FilledButton(
                    onPressed: () {
                      SmartDialog.dismiss();
                      _startInAppDownload(
                        tagName: tagName,
                        asset: androidAsset,
                        mirrorPrefix: activePrefix,
                      );
                    },
                    child: const Text('立即更新'),
                  ),
                ] else if (Platform.isWindows) ...[
                  desktopDownloadBtn('zip', ext: 'zip'),
                  desktopDownloadBtn('exe', ext: 'exe'),
                ] else if (Platform.isLinux) ...[
                  desktopDownloadBtn('rpm', ext: 'rpm'),
                  desktopDownloadBtn('deb', ext: 'deb'),
                  desktopDownloadBtn('targz', ext: 'tar.gz'),
                ] else
                  desktopDownloadBtn('Github'),
              ],
            );
          },
        );
      },
    );
  }

  static Future<bool> _isValidApkFile(File file, int expectedSize) async {
    if (!file.existsSync()) return false;
    final len = file.lengthSync();
    if (len < 1024 * 1024) return false;
    if (expectedSize > 0 && len != expectedSize) return false;
    RandomAccessFile? raf;
    try {
      raf = await file.open();
      final header = await raf.read(4);
      // APK is a ZIP archive starting with PK\x03\x04
      return header.length == 4 &&
          header[0] == 0x50 &&
          header[1] == 0x4B &&
          header[2] == 0x03 &&
          header[3] == 0x04;
    } catch (_) {
      return false;
    } finally {
      await raf?.close();
    }
  }

  static Future<void> _triggerApkInstall(
    String apkPath,
    void Function(_DownloadState) updateState,
    int totalBytes,
  ) async {
    try {
      final res = await _channel.invokeMethod<String>('installApk', {
        'path': apkPath,
      });
      if (res == 'needs_permission') {
        updateState(
          _DownloadState(
            phase: _DownloadPhase.needsPermission,
            received: totalBytes,
            total: totalBytes,
            apkPath: apkPath,
          ),
        );
        SmartDialog.showToast('请先允许「安装未知应用」，返回后再点「立即安装」');
      } else {
        updateState(
          _DownloadState(
            phase: _DownloadPhase.completed,
            received: totalBytes,
            total: totalBytes,
            apkPath: apkPath,
          ),
        );
      }
    } catch (e) {
      updateState(
        _DownloadState(
          phase: _DownloadPhase.failed,
          apkPath: apkPath,
          errorMessage: '调起系统安装器失败：$e',
        ),
      );
    }
  }

  static Future<void> _startInAppDownload({
    required String tagName,
    required _ReleaseAsset asset,
    required String mirrorPrefix,
  }) async {
    final downloadUrl = _applyMirror(asset.url, mirrorPrefix);
    final stateNotifier = ValueNotifier<_DownloadState>(
      _DownloadState(
        phase: _DownloadPhase.downloading,
        total: asset.size,
      ),
    );
    bool disposed = false;
    void updateState(_DownloadState next) {
      if (!disposed) {
        stateNotifier.value = next;
      }
    }

    CancelToken cancelToken = CancelToken();

    Future<void> runDownload() async {
      cancelToken = CancelToken();
      updateState(
        _DownloadState(
          phase: _DownloadPhase.downloading,
          total: asset.size,
        ),
      );

      final dio = _createDio(receiveTimeout: const Duration(seconds: 60));
      File? partFile;
      try {
        final updateDir = await _channel.invokeMethod<String>('getUpdateDir');
        if (updateDir == null || updateDir.isEmpty) {
          throw StateError('无法获取更新缓存目录');
        }

        final safeTag = tagName.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
        final fileName = '${safeTag}_${asset.name}';
        final targetPath = '$updateDir/$fileName';
        final targetFile = File(targetPath);

        if (await _isValidApkFile(targetFile, asset.size)) {
          final len = targetFile.lengthSync();
          updateState(
            _DownloadState(
              phase: _DownloadPhase.completed,
              received: len,
              total: len,
              apkPath: targetPath,
            ),
          );
          await _triggerApkInstall(targetPath, updateState, len);
          return;
        }

        await _cleanupOldApks();

        final partPath = '$targetPath.part';
        partFile = File(partPath);
        if (partFile.existsSync()) {
          partFile.deleteSync();
        }

        int lastBytes = 0;
        int lastTickMs = DateTime.now().millisecondsSinceEpoch;
        double currentSpeed = 0;

        await dio.download(
          downloadUrl,
          partPath,
          cancelToken: cancelToken,
          deleteOnError: true,
          onReceiveProgress: (received, total) {
            if (disposed || cancelToken.isCancelled) return;
            final nowMs = DateTime.now().millisecondsSinceEpoch;
            final dtMs = nowMs - lastTickMs;
            if (dtMs >= 250 || (total > 0 && received >= total)) {
              if (dtMs > 0) {
                currentSpeed = (received - lastBytes) * 1000.0 / dtMs;
              }
              lastBytes = received;
              lastTickMs = nowMs;
              updateState(
                _DownloadState(
                  phase: _DownloadPhase.downloading,
                  received: received,
                  total: total > 0 ? total : asset.size,
                  speedBytesPerSec: currentSpeed,
                ),
              );
            }
          },
        );

        if (!await _isValidApkFile(partFile, asset.size)) {
          await partFile.delete();
          throw const FormatException('安装包校验失败（文件不完整或镜像异常）');
        }

        if (targetFile.existsSync()) {
          targetFile.deleteSync();
        }
        await partFile.rename(targetPath);

        final finalLen = targetFile.lengthSync();
        updateState(
          _DownloadState(
            phase: _DownloadPhase.completed,
            received: finalLen,
            total: finalLen,
            apkPath: targetPath,
          ),
        );
        await _triggerApkInstall(targetPath, updateState, finalLen);
      } on DioException catch (e) {
        if (CancelToken.isCancel(e)) {
          if (partFile != null && partFile.existsSync()) {
            partFile.deleteSync();
          }
          return;
        }
        updateState(
          _DownloadState(
            phase: _DownloadPhase.failed,
            errorMessage: '下载失败：${e.message ?? e.type.name}',
          ),
        );
      } catch (e) {
        updateState(
          _DownloadState(
            phase: _DownloadPhase.failed,
            errorMessage: '$e',
          ),
        );
      } finally {
        dio.close();
      }
    }

    const dialogTag = 'pili_apk_update_dialog';
    unawaited(runDownload());

    await SmartDialog.show(
      tag: dialogTag,
      backType: SmartBackType.block,
      clickMaskDismiss: false,
      builder: (context) {
        final colorScheme = ColorScheme.of(context);
        return ValueListenableBuilder<_DownloadState>(
          valueListenable: stateNotifier,
          builder: (context, state, _) {
            final title = switch (state.phase) {
              _DownloadPhase.downloading => '正在下载更新 $tagName',
              _DownloadPhase.completed => '下载完成，准备安装',
              _DownloadPhase.needsPermission => '需要授权安装未知应用',
              _DownloadPhase.failed => '更新下载失败',
            };
            final percent = state.progress != null
                ? '${(state.progress! * 100).toStringAsFixed(1)}%'
                : '';

            return AlertDialog(
              title: Text(title),
              content: SizedBox(
                width: 300,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (state.phase == _DownloadPhase.downloading) ...[
                      LinearProgressIndicator(value: state.progress),
                      const SizedBox(height: 10),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            state.total > 0
                                ? '${_formatBytes(state.received)} / ${_formatBytes(state.total)}'
                                : _formatBytes(state.received),
                            style: TextStyle(
                              fontSize: 12,
                              color: colorScheme.outline,
                            ),
                          ),
                          Text(
                            [
                              if (percent.isNotEmpty) percent,
                              if (state.speedBytesPerSec > 0)
                                '${_formatBytes(state.speedBytesPerSec.round())}/s',
                            ].join(' · '),
                            style: TextStyle(
                              fontSize: 12,
                              color: colorScheme.primary,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        mirrorPrefix.isEmpty
                            ? '线路：直连 GitHub'
                            : '线路：镜像加速 ($mirrorPrefix)',
                        style: TextStyle(
                          fontSize: 11,
                          color: colorScheme.outline,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ] else if (state.phase == _DownloadPhase.completed) ...[
                      const Text(
                        '安装包已校验完成并调起系统安装器。如未自动弹出，请点击下方「立即安装」。',
                        style: TextStyle(fontSize: 13.5),
                      ),
                    ] else if (state.phase ==
                        _DownloadPhase.needsPermission) ...[
                      const Text(
                        '请在系统设置中开启「允许来自此来源的应用」，开启后返回点击「立即安装」。',
                        style: TextStyle(fontSize: 13.5),
                      ),
                    ] else ...[
                      Text(
                        state.errorMessage ?? '网络异常，请重试或切换下载线路。',
                        style: TextStyle(
                          fontSize: 13,
                          color: colorScheme.error,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              actions: [
                if (state.phase == _DownloadPhase.downloading)
                  TextButton(
                    onPressed: () {
                      cancelToken.cancel('user_cancelled');
                      SmartDialog.dismiss(tag: dialogTag);
                      SmartDialog.showToast('已取消下载');
                    },
                    child: const Text('取消下载'),
                  )
                else if (state.phase == _DownloadPhase.completed ||
                    state.phase == _DownloadPhase.needsPermission) ...[
                  TextButton(
                    onPressed: () => SmartDialog.dismiss(tag: dialogTag),
                    child: Text(
                      '关闭',
                      style: TextStyle(color: colorScheme.outline),
                    ),
                  ),
                  FilledButton(
                    onPressed: state.apkPath == null
                        ? null
                        : () => _triggerApkInstall(
                            state.apkPath!,
                            updateState,
                            state.total,
                          ),
                    child: const Text('立即安装'),
                  ),
                ] else ...[
                  TextButton(
                    onPressed: () => SmartDialog.dismiss(tag: dialogTag),
                    child: Text(
                      '关闭',
                      style: TextStyle(color: colorScheme.outline),
                    ),
                  ),
                  TextButton(
                    onPressed: () {
                      SmartDialog.dismiss(tag: dialogTag);
                      PageUtils.launchURL(downloadUrl);
                    },
                    child: const Text('浏览器直链'),
                  ),
                  FilledButton(
                    onPressed: () => unawaited(runDownload()),
                    child: const Text('重试'),
                  ),
                ],
              ],
            );
          },
        );
      },
    );

    disposed = true;
    stateNotifier.dispose();
  }

  // 下载适用于当前系统的安装包（桌面端或兜底浏览器下载）
  static Future<void> onDownload(Map data, {String? ext}) async {
    SmartDialog.dismiss();
    try {
      void download(String plat) {
        if (data['assets'].isNotEmpty) {
          for (Map<String, dynamic> i in data['assets']) {
            final String name = i['name'];
            if (name.contains(plat) &&
                (ext == null || ext.isEmpty ? true : name.endsWith(ext))) {
              PageUtils.launchURL(i['browser_download_url']);
              return;
            }
          }
          throw UnsupportedError('platform not found: $plat');
        }
      }

      if (Platform.isAndroid) {
        final androidInfo = await DeviceInfoPlugin().androidInfo;
        download(androidInfo.supportedAbis.first);
      } else {
        download(Platform.operatingSystem);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('download error: $e');
      PageUtils.launchURL('${Constants.sourceCodeUrl}/releases/latest');
    }
  }
}
