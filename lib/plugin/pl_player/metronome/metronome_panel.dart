import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/metronome/metronome_controller.dart';
import 'package:get/get.dart';
import 'package:material_design_icons_flutter/material_design_icons_flutter.dart';
import 'package:material_ui/material_ui.dart';

/// Bottom-sheet control panel for BPM analysis, practice metronome, and bar-quantized AB loop.
class MetronomePanel extends StatelessWidget {
  const MetronomePanel({
    super.key,
    required this.plPlayerController,
  });

  final PlPlayerController plPlayerController;

  MetronomeController get ctr => plPlayerController.metronome;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
      child: SingleChildScrollView(
        child: Obx(() {
          final mode = ctr.mode.value;
          final status = ctr.status.value;
          final data = ctr.trackData.value;
          final err = ctr.errorMessage.value;
          final warn = ctr.warningMessage.value;
          final speed = plPlayerController.playbackSpeed;

          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(MdiIcons.metronome, size: 20, color: cs.primary),
                  const SizedBox(width: 8),
                  Text(
                    '节拍器与小节循环',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const Spacer(),
                  if (data != null && status == MetronomeStatus.ready)
                    TextButton.icon(
                      onPressed: () => ctr.analyzeCurrentTrack(force: true),
                      icon: const Icon(Icons.refresh, size: 16),
                      label: const Text('重新分析'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),

              // 3-Mode selector: Off / Mixed / Metronome Only
              SegmentedButton<MetronomeMode>(
                showSelectedIcon: false,
                segments: MetronomeMode.values
                    .map(
                      (m) => ButtonSegment<MetronomeMode>(
                        value: m,
                        label: Text(m.label),
                      ),
                    )
                    .toList(),
                selected: {mode},
                onSelectionChanged: (sel) => ctr.setMode(sel.first),
              ),
              const SizedBox(height: 12),

              // Status / BPM Display Card
              _buildStatusCard(context, status, data, err, speed),

              if (warn != null && status != MetronomeStatus.error) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: cs.tertiaryContainer.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 16,
                        color: cs.onTertiaryContainer,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          warn,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onTertiaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],

              // Bar Loop Section (when BPM & bar grid are ready)
              if (status == MetronomeStatus.ready && data != null) ...[
                const SizedBox(height: 14),
                _buildBarLoopSection(context),
                const SizedBox(height: 14),
                const Divider(height: 1),
                const SizedBox(height: 12),
                _buildTempoCalibration(context, data),
                const SizedBox(height: 10),
                _buildMeterRow(context),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: ctr.alignCurrentBeatAsDownbeat,
                        icon: const Icon(Icons.my_location, size: 16),
                        label: const Text('对齐当前拍为第 1 拍'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.outlined(
                      tooltip: '重置微调',
                      onPressed: ctr.resetTrackEdits,
                      icon: const Icon(Icons.restore, size: 18),
                    ),
                  ],
                ),
              ],

              const SizedBox(height: 14),
              const Divider(height: 1),
              const SizedBox(height: 10),

              // Volume slider
              _buildSliderRow(
                context: context,
                label: '节拍音量',
                valueText: '${(ctr.volume.value * 100).round()}%',
                value: ctr.volume.value,
                min: 0.1,
                max: 1.4,
                divisions: 26,
                onChanged: ctr.setVolume,
              ),

              // Manual sync offset slider (-300..+300 ms)
              _buildSliderRow(
                context: context,
                label: '同步微调',
                valueText:
                    '${ctr.manualOffsetMs.value >= 0 ? '+' : ''}${ctr.manualOffsetMs.value.round()} ms',
                value: ctr.manualOffsetMs.value,
                min: -300,
                max: 300,
                divisions: 120,
                onChanged: ctr.setManualOffsetMs,
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () =>
                        ctr.setManualOffsetMs(ctr.manualOffsetMs.value - 10),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    child: const Text('-10ms'),
                  ),
                  TextButton(
                    onPressed: () => ctr.setManualOffsetMs(0),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    child: const Text('归零'),
                  ),
                  TextButton(
                    onPressed: () =>
                        ctr.setManualOffsetMs(ctr.manualOffsetMs.value + 10),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    child: const Text('+10ms'),
                  ),
                ],
              ),
            ],
          );
        }),
      ),
    );
  }

  Widget _buildBarLoopSection(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final curBar = ctr.currentBar.value;
    final active = ctr.loopEnabled.value;
    final sBar = ctr.loopStartBar.value;
    final eBar = ctr.loopEndBar.value;
    final pendingA = ctr.pendingLoopABar.value;
    final leadIn = ctr.loopLeadIn.value;
    final isLocal = ctr.isLocalPlayback.value;
    final isCaching = ctr.isCachingForPractice.value;
    final cacheProg = ctr.cacheProgress.value;
    final cacheText = ctr.cacheStatusText.value;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: active
            ? cs.primaryContainer.withValues(alpha: 0.32)
            : cs.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(12),
        border: active
            ? Border.all(color: cs.primary.withValues(alpha: 0.55), width: 1)
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.repeat_rounded, size: 18, color: cs.primary),
              const SizedBox(width: 6),
              Text(
                '小节循环',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: cs.secondaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  'Bar $curBar',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.onSecondaryContainer,
                  ),
                ),
              ),
              if (isLocal) ...[
                const SizedBox(width: 5),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.green.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Text(
                    '本地零加载',
                    style: TextStyle(
                      fontSize: 10,
                      color: Colors.greenAccent,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
              const Spacer(),
              TextButton(
                onPressed: ctr.setCurrentBarAsBarOne,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                ),
                child: const Text('设为第1小节', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
          if (isCaching) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '正在本地缓存练习视频（$cacheText）...',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.primary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      LinearProgressIndicator(
                        value: cacheProg >= 0 ? cacheProg : null,
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                TextButton(
                  onPressed: ctr.cancelPracticeCache,
                  child: const Text('取消'),
                ),
              ],
            ),
          ] else if (!isLocal) ...[
            const SizedBox(height: 4),
            Text(
              '开启循环时将自动临时缓存当前视频到本地（最多保留 3 首），避免回跳时联网转圈',
              style: theme.textTheme.labelSmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 8),

          // Quick loop presets: current 1/2/4/8 bars + previous 2/4 bars
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final cnt in const [1, 2, 4, 8])
                ActionChip(
                  label: Text('当前 $cnt 小节'),
                  onPressed: () => ctr.quickLoopBars(cnt, previous: false),
                  visualDensity: VisualDensity.compact,
                ),
              ActionChip(
                label: const Text('前 2 小节'),
                onPressed: () => ctr.quickLoopBars(2, previous: true),
                visualDensity: VisualDensity.compact,
              ),
              ActionChip(
                label: const Text('前 4 小节'),
                onPressed: () => ctr.quickLoopBars(4, previous: true),
                visualDensity: VisualDensity.compact,
              ),
              ActionChip(
                label: Text(pendingA != null ? 'A: Bar $pendingA' : '设 A 点'),
                onPressed: ctr.markLoopA,
                visualDensity: VisualDensity.compact,
              ),
              ActionChip(
                label: const Text('设 B 点'),
                onPressed: ctr.markLoopB,
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),

          // Active loop adjustment bar
          if (active && sBar != null && eBar != null) ...[
            const SizedBox(height: 10),
            const Divider(height: 1),
            const SizedBox(height: 8),
            Row(
              children: [
                IconButton.filledTonal(
                  tooltip: '整段前移 1 小节',
                  onPressed: () => ctr.shiftLoopBars(-1),
                  icon: const Icon(Icons.chevron_left, size: 18),
                  visualDensity: VisualDensity.compact,
                ),
                Expanded(
                  child: Text(
                    'Bar $sBar ~ $eBar（${eBar - sBar + 1} 小节）',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.bold,
                      color: cs.primary,
                    ),
                  ),
                ),
                IconButton.filledTonal(
                  tooltip: '整段后移 1 小节',
                  onPressed: () => ctr.shiftLoopBars(1),
                  icon: const Icon(Icons.chevron_right, size: 18),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Text('起点', style: theme.textTheme.labelSmall),
                IconButton(
                  tooltip: '起点提前 1 小节',
                  onPressed: () => ctr.adjustLoopStart(-1),
                  icon: const Icon(Icons.remove_circle_outline, size: 18),
                  visualDensity: VisualDensity.compact,
                ),
                IconButton(
                  tooltip: '起点延后 1 小节',
                  onPressed: () => ctr.adjustLoopStart(1),
                  icon: const Icon(Icons.add_circle_outline, size: 18),
                  visualDensity: VisualDensity.compact,
                ),
                const Spacer(),
                Text('终点', style: theme.textTheme.labelSmall),
                IconButton(
                  tooltip: '终点提前 1 小节',
                  onPressed: () => ctr.adjustLoopEnd(-1),
                  icon: const Icon(Icons.remove_circle_outline, size: 18),
                  visualDensity: VisualDensity.compact,
                ),
                IconButton(
                  tooltip: '终点延后 1 小节',
                  onPressed: () => ctr.adjustLoopEnd(1),
                  icon: const Icon(Icons.add_circle_outline, size: 18),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            Row(
              children: [
                FilterChip(
                  label: const Text('预备 1 小节'),
                  selected: leadIn,
                  onSelected: ctr.toggleLoopLeadIn,
                  visualDensity: VisualDensity.compact,
                ),
                const Spacer(),
                TextButton.icon(
                  onPressed: ctr.jumpToLoopStart,
                  icon: const Icon(Icons.replay, size: 16),
                  label: const Text('回起点'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                ),
                TextButton.icon(
                  onPressed: () => ctr.clearLoop(showToast: true),
                  icon: const Icon(Icons.close, size: 16),
                  label: const Text('关闭'),
                  style: TextButton.styleFrom(
                    foregroundColor: cs.error,
                    visualDensity: VisualDensity.compact,
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStatusCard(
    BuildContext context,
    MetronomeStatus status,
    BpmTrackData? data,
    String? err,
    double speed,
  ) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(12),
      ),
      child: switch (status) {
        MetronomeStatus.idle => Row(
          children: [
            Expanded(
              child: Text(
                '按需分析当前音轨 BPM 并识别小节网格，支持倍速同步、纯节拍与小节循环练习',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(width: 10),
            FilledButton(
              onPressed: () => ctr.analyzeCurrentTrack(force: false),
              child: const Text('分析 BPM'),
            ),
          ],
        ),
        MetronomeStatus.analyzing => Row(
          children: [
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 12),
            const Expanded(child: Text('正在解码并分析音轨节奏...')),
            TextButton(
              onPressed: ctr.cancelAnalysis,
              child: const Text('取消'),
            ),
          ],
        ),
        MetronomeStatus.error => Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.error_outline, size: 18, color: cs.error),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                err ?? '分析失败',
                style: theme.textTheme.bodySmall?.copyWith(color: cs.error),
              ),
            ),
            TextButton(
              onPressed: () => ctr.analyzeCurrentTrack(force: true),
              child: const Text('重试'),
            ),
          ],
        ),
        MetronomeStatus.ready when data != null => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(
                  data.effectiveBpm.toStringAsFixed(1),
                  style: theme.textTheme.headlineMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: cs.primary,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  'BPM',
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: cs.secondaryContainer,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    data.isSteady ? '恒定节拍' : '自适应变速',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: cs.onSecondaryContainer,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              speed != 1.0
                  ? '倍速 ${speed}x → ${(data.effectiveBpm * speed).toStringAsFixed(1)} BPM · 相位 ${(data.customPhaseOffsetSec * 1000).round()}ms · 重拍 #${data.downbeatShift + 1}'
                  : '相位 ${(data.customPhaseOffsetSec * 1000).round()}ms · 重拍 #${data.downbeatShift + 1} · ${(data.sourceSampleRate > 0 ? '${(data.sourceSampleRate / 1000).toStringAsFixed(1)}kHz · ' : '')}置信度 ${(data.confidence * 100).round()}%',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
        _ => const SizedBox.shrink(),
      },
    );
  }

  Widget _buildTempoCalibration(BuildContext context, BpmTrackData data) {
    return Row(
      children: [
        const Text('倍频'),
        const SizedBox(width: 8),
        for (final pair in const [(0.5, '÷2'), (1.0, '×1'), (2.0, '×2')]) ...[
          ChoiceChip(
            label: Text(pair.$2),
            selected: (data.tempoMultiplier - pair.$1).abs() < 0.05,
            onSelected: (_) => ctr.setTempoMultiplier(pair.$1),
            visualDensity: VisualDensity.compact,
          ),
          const SizedBox(width: 6),
        ],
        if (data.isSteady) ...[
          const Spacer(),
          IconButton.filledTonal(
            tooltip: 'BPM -1',
            onPressed: () => ctr.nudgeBpm(-1.0),
            icon: const Icon(Icons.remove, size: 16),
            visualDensity: VisualDensity.compact,
          ),
          const SizedBox(width: 4),
          IconButton.filledTonal(
            tooltip: 'BPM +1',
            onPressed: () => ctr.nudgeBpm(1.0),
            icon: const Icon(Icons.add, size: 16),
            visualDensity: VisualDensity.compact,
          ),
        ],
      ],
    );
  }

  Widget _buildMeterRow(BuildContext context) {
    final sig = ctr.timeSignature.value;
    const options = [(0, '无重音'), (2, '2/4'), (3, '3/4'), (4, '4/4')];
    return Row(
      children: [
        const Text('拍号'),
        const SizedBox(width: 8),
        Expanded(
          child: Wrap(
            spacing: 6,
            children: options
                .map(
                  (o) => ChoiceChip(
                    label: Text(o.$2),
                    selected: sig == o.$1,
                    onSelected: (_) => ctr.setTimeSignature(o.$1),
                    visualDensity: VisualDensity.compact,
                  ),
                )
                .toList(),
          ),
        ),
      ],
    );
  }

  Widget _buildSliderRow({
    required BuildContext context,
    required String label,
    required String valueText,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required ValueChanged<double> onChanged,
  }) {
    final theme = Theme.of(context);
    return Row(
      children: [
        SizedBox(
          width: 62,
          child: Text(label, style: theme.textTheme.bodySmall),
        ),
        Expanded(
          child: Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: divisions,
            onChanged: onChanged,
          ),
        ),
        SizedBox(
          width: 56,
          child: Text(
            valueText,
            textAlign: TextAlign.end,
            style: theme.textTheme.bodySmall,
          ),
        ),
      ],
    );
  }
}
