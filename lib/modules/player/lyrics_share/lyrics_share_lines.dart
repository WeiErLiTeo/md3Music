/// 把播放器歌词转换为分享候选项，并计算当前行/已选行。
library;

import '../../../widgets/apple_lyrics/models/lyric_line.dart';

class LyricsShareLine {
  const LyricsShareLine({
    required this.text,
    required this.startTimeMs,
    required this.durationMs,
    this.translation,
  });

  final String text;
  final int startTimeMs;
  final int durationMs;

  /// 对应译文（已 trim，空则 null）；卡片开启「显示译文」时才渲染。
  final String? translation;
}

/// 过滤空行并 trim；保留主行文本与可选译文（不拼音译）。
List<LyricsShareLine> prepareLyricsShareLines(Iterable<LyricLine> lines) {
  final result = <LyricsShareLine>[];
  for (final line in lines) {
    final text = line.text.trim();
    if (text.isEmpty) continue;
    final translation = line.translation?.trim();
    result.add(
      LyricsShareLine(
        text: text,
        startTimeMs: line.startTime,
        durationMs: line.duration,
        translation:
            translation == null || translation.isEmpty ? null : translation,
      ),
    );
  }
  return result;
}

/// 返回 [positionMs] 对应的歌词行下标；行间伴奏空隙或早于首行返回 -1。
///
/// 传入的 [positionMs] 应已完成播放器歌词偏移/延迟补偿。LRC 行 duration 为 0
/// 时沿用「持续到下一行」；有明确 duration 时，结束到下一行之间视为空隙。
int lyricsShareCurrentIndex(
  List<LyricsShareLine> lines,
  int positionMs,
) {
  if (lines.isEmpty || positionMs < lines.first.startTimeMs) return -1;
  var index = -1;
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].startTimeMs <= positionMs) {
      index = i;
    } else {
      break;
    }
  }
  if (index < 0) return -1;
  final line = lines[index];
  final bool hasNext = index + 1 < lines.length;
  final int effectiveEnd;
  if (line.durationMs > 0) {
    effectiveEnd = line.startTimeMs + line.durationMs;
  } else if (hasNext) {
    effectiveEnd = lines[index + 1].startTimeMs;
  } else {
    return index;
  }
  if (positionMs <= effectiveEnd) return index;
  if (!hasNext || line.durationMs <= 0) return index;
  return -1;
}

/// 把长按选择栏传出的可见行映射回分享候选项下标。
List<int> lyricsShareIndicesForSelection(
  List<LyricsShareLine> candidates,
  Iterable<LyricLine> selected,
) {
  final used = <int>{};
  final result = <int>[];
  for (final source in selected) {
    final text = source.text.trim();
    if (text.isEmpty) continue;
    var matched = -1;
    for (var i = 0; i < candidates.length; i++) {
      if (used.contains(i)) continue;
      if (candidates[i].startTimeMs == source.startTime &&
          candidates[i].text == text) {
        matched = i;
        break;
      }
    }
    if (matched < 0) {
      for (var i = 0; i < candidates.length; i++) {
        if (used.contains(i)) continue;
        if (candidates[i].startTimeMs == source.startTime) {
          matched = i;
          break;
        }
      }
    }
    if (matched >= 0) {
      used.add(matched);
      result.add(matched);
    }
  }
  result.sort();
  return result;
}