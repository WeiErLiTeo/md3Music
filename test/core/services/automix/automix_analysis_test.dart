import 'package:flutter_test/flutter_test.dart';
import 'package:md3music/core/services/automix/automix_analysis.dart';

void main() {
  test('usable：BPM 有效且置信度达标才算可用', () {
    final ok = AutomixAnalysis(
      key: 'k', bpm: 124, confidence: 0.6, firstBeatSec: 0.12,
      rhythmDensity: 0.5, loudnessDbfs: -12, windowMs: 25000,
      analyzedAtMs: 1,
    );
    expect(ok.usable, isTrue);
    expect(ok.copyWith(bpm: 0).usable, isFalse);
    expect(ok.copyWith(confidence: 0.2).usable, isFalse);
  });

  test('JSON 往返一致', () {
    final a = AutomixAnalysis(
      key: 'k', bpm: 124.5, confidence: 0.61, firstBeatSec: 0.12,
      rhythmDensity: 0.5, loudnessDbfs: -12.25, windowMs: 25000,
      analyzedAtMs: 1700000000000,
    );
    final b = AutomixAnalysis.fromJson(a.toJson())!;
    expect(b.bpm, closeTo(124.5, 1e-9));
    expect(b.loudnessDbfs, closeTo(-12.25, 1e-9));
    expect(b.key, 'k');
  });

  test('字段缺失/类型错误时 fromJson 返回 null 而不是抛异常', () {
    expect(AutomixAnalysis.fromJson({'bpm': 120}), isNull);
    expect(AutomixAnalysis.fromJson(<String, dynamic>{}), isNull);
  });

  test('peakDbfs 往返一致', () {
    final a = AutomixAnalysis(
      key: 'k', bpm: 124.5, confidence: 0.61, firstBeatSec: 0.12,
      rhythmDensity: 0.5, loudnessDbfs: -12.25, windowMs: 25000,
      analyzedAtMs: 1700000000000, peakDbfs: -0.8,
    );
    final b = AutomixAnalysis.fromJson(a.toJson())!;
    expect(b.peakDbfs, closeTo(-0.8, 1e-9));
  });

  test('旧缓存没有 peakDbfs 字段：按 null 兼容，不判为损坏', () {
    // 升级前落盘的 JSON 长这样（没有 peakDbfs 键）。
    final legacy = <String, dynamic>{
      'key': 'k', 'bpm': 124.5, 'confidence': 0.61, 'firstBeatSec': 0.12,
      'rhythmDensity': 0.5, 'loudnessDbfs': -12.25, 'windowMs': 25000,
      'analyzedAtMs': 1700000000000,
    };
    final a = AutomixAnalysis.fromJson(legacy);
    expect(a, isNotNull);
    expect(a!.peakDbfs, isNull);
    // 未知峰值 → 音量均衡不会给正增益（见 calcGainDb 的单测）。
    expect(a.toJson().containsKey('peakDbfs'), isFalse);
  });

  test('尾部窗口字段与 P1 曲线字段往返一致，版本号写进 JSON', () {
    final a = AutomixAnalysis(
      key: 'k', bpm: 120, confidence: 0.8, firstBeatSec: 0.1,
      rhythmDensity: 0.5, loudnessDbfs: -12, windowMs: 25000,
      analyzedAtMs: 1, peakDbfs: -1.0,
      tailBpm: 128.5, tailConfidence: 0.72, tailFirstBeatSec: 101.25,
      tailChecked: true,
      loudnessCurve: const <double>[-10, -12.5, -9.25, -11],
      tailLoudnessCurve: const <double>[-11, -14, -20, -24],
      tailCurveStartSec: 99.5,
      fadeOutStartSec: 120.25,
      barPhase: 2,
      tailBarPhase: 3,
    );
    final b = AutomixAnalysis.fromJson(a.toJson())!;
    expect(b.tailBpm, closeTo(128.5, 1e-9));
    expect(b.tailConfidence, closeTo(0.72, 1e-9));
    expect(b.tailFirstBeatSec, closeTo(101.25, 1e-9));
    expect(b.tailChecked, isTrue);
    expect(b.analysisVersion, kAutomixAnalysisVersion);
    expect(b.tailUsable, isTrue);
    expect(b.loudnessCurve, const <double>[-10, -12.5, -9.25, -11]);
    expect(b.tailLoudnessCurve, const <double>[-11, -14, -20, -24]);
    expect(b.tailCurveStartSec, closeTo(99.5, 1e-9));
    expect(b.fadeOutStartSec, closeTo(120.25, 1e-9));
    expect(b.barPhase, 2);
    expect(b.tailBarPhase, 3);
  });

  test('P1 曲线字段缺省 / 非法值：fromJson 安全降级为 null', () {
    final legacy = <String, dynamic>{
      'key': 'k', 'bpm': 120, 'confidence': 0.8, 'firstBeatSec': 0.1,
      'rhythmDensity': 0.5, 'loudnessDbfs': -12, 'windowMs': 25000,
      'analyzedAtMs': 1, 'v': kAutomixAnalysisVersion,
      'loudnessCurve': <dynamic>[1, 'bad'],
      'barPhase': 9,
      'tailBarPhase': -1,
    };
    final a = AutomixAnalysis.fromJson(legacy)!;
    expect(a.loudnessCurve, isNull);
    expect(a.tailLoudnessCurve, isNull);
    expect(a.tailCurveStartSec, isNull);
    expect(a.fadeOutStartSec, isNull);
    expect(a.barPhase, isNull);
    expect(a.tailBarPhase, isNull);
  });

  test('旧缓存（无 v / 无 tail 字段）：版本按 1 处理，尾部回退曲首', () {
    final legacy = <String, dynamic>{
      'key': 'k', 'bpm': 120, 'confidence': 0.61, 'firstBeatSec': 0.12,
      'rhythmDensity': 0.5, 'loudnessDbfs': -12.25, 'windowMs': 25000,
      'analyzedAtMs': 1700000000000, 'peakDbfs': -1.2,
    };
    final a = AutomixAnalysis.fromJson(legacy)!;
    expect(a.analysisVersion, 1);
    expect(a.tailBpm, isNull);
    expect(a.tailUsable, isFalse);
    expect(a.endingBpm, closeTo(120, 1e-9));
    expect(a.endingFirstBeatSec, closeTo(0.12, 1e-9));
    expect(a.endingUsable, isTrue);
  });

  test('尾部节拍可用时 endingBpm / endingFirstBeatSec 优先用尾部', () {
    final a = AutomixAnalysis(
      key: 'k', bpm: 100, confidence: 0.8, firstBeatSec: 0.1,
      rhythmDensity: 0.5, loudnessDbfs: -12, windowMs: 25000,
      analyzedAtMs: 1, peakDbfs: -1.0,
      tailBpm: 128, tailConfidence: 0.7, tailFirstBeatSec: 180.2,
    );
    expect(a.endingBpm, closeTo(128, 1e-9));
    expect(a.endingFirstBeatSec, closeTo(180.2, 1e-9));
    // 曲首不可用但尾部可用：outgoing 仍算有节拍信息
    final headBad = AutomixAnalysis(
      key: 'k', bpm: 100, confidence: 0.1, firstBeatSec: 0.1,
      rhythmDensity: 0.5, loudnessDbfs: -12, windowMs: 25000,
      analyzedAtMs: 1, peakDbfs: -1.0,
      tailBpm: 128, tailConfidence: 0.7, tailFirstBeatSec: 180.2,
    );
    expect(headBad.usable, isFalse);
    expect(headBad.endingUsable, isTrue);
    // 尾部置信度不足 → 回退曲首
    final tailBad = AutomixAnalysis(
      key: 'k', bpm: 100, confidence: 0.8, firstBeatSec: 0.1,
      rhythmDensity: 0.5, loudnessDbfs: -12, windowMs: 25000,
      analyzedAtMs: 1, peakDbfs: -1.0,
      tailBpm: 128, tailConfidence: 0.1, tailFirstBeatSec: 180.2,
    );
    expect(tailBad.tailUsable, isFalse);
    expect(tailBad.endingBpm, closeTo(100, 1e-9));
  });
}
