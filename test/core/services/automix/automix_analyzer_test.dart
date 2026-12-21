import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:md3music/core/services/automix/automix_analysis.dart';
import 'package:md3music/core/services/automix/automix_analysis_store.dart';
import 'package:md3music/core/services/automix/automix_analyzer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('缓存命中时不再调用原生解码', () async {
    final calls = <MethodCall>[];
    final analyzer = AutomixAnalyzer.forTest(
      store: AutomixAnalysisStore(directory: await Directory.systemTemp.createTemp('a')),
      handler: (call) async {
        calls.add(call);
        return null;
      },
    );
    await analyzer.store.write(AutomixAnalysis(
      key: 'song1|h', bpm: 120, confidence: 0.8, firstBeatSec: 0.1,
      rhythmDensity: 0.4, loudnessDbfs: -12, windowMs: 25000, analyzedAtMs: 1,
      // 带峰值的缓存条目才允许直接命中（缺峰值的老缓存要重算，见下一个用例）
      peakDbfs: -1.2,
      // 已做过曲尾窗口检查（否则带 durationMs 的调用会重算补齐）
      tailChecked: true,
    ));
    final a = await analyzer.analyze(key: 'song1|h', url: 'http://x/y.mp3');
    expect(a!.bpm, closeTo(120, 1e-9));
    expect(calls, isEmpty);
  });

  test('升级前的老缓存（无峰值）：重算一次补齐 peakDbfs', () async {
    const sr = 48000;
    final pcm = Int16List(sr * 20);
    // 120BPM 点击轨：保证重算能测出节拍（否则会走失败抑制分支）
    final period = (sr * 60.0 / 120).round();
    for (var t = 0; t + 200 < pcm.length; t += period) {
      for (var k = 0; k < 200; k++) {
        pcm[t + k] = (30000 * (1 - k / 200) * (k % 2 == 0 ? 1 : -1)).round();
      }
    }
    final bytes = Uint8List.view(pcm.buffer, 0, pcm.length * 2);
    var decodeCalls = 0;
    final analyzer = AutomixAnalyzer.forTest(
      store: AutomixAnalysisStore(directory: await Directory.systemTemp.createTemp('a2')),
      handler: (call) async {
        decodeCalls++;
        return <String, dynamic>{
          'sampleRate': sr,
          'pcm': bytes,
          'decodedMs': 20000,
        };
      },
    );
    // 模拟旧版本落盘：没有 peakDbfs 键。
    await analyzer.store.write(AutomixAnalysis(
      key: 'song1|h', bpm: 120, confidence: 0.8, firstBeatSec: 0.1,
      rhythmDensity: 0.4, loudnessDbfs: -12, windowMs: 25000, analyzedAtMs: 1,
    ));
    final a = await analyzer.analyze(key: 'song1|h', url: 'http://x/y.mp3');
    expect(a, isNotNull);
    expect(decodeCalls, 1, reason: '缺峰值必须重算一次');
    expect(a!.peakDbfs, isNotNull);
    // 重算后落盘带峰值，再问就命中缓存、不再解码。
    final again = await analyzer.analyze(key: 'song1|h', url: 'http://x/y.mp3');
    expect(again!.peakDbfs, isNotNull);
    expect(decodeCalls, 1);
  });

  test('120BPM PCM 走完整链路测出 ≈120 并写入缓存', () async {
    const sr = 48000;
    final pcm = Int16List(sr * 20);
    final period = (sr * 60.0 / 120).round();
    for (var t = 0; t + 200 < pcm.length; t += period) {
      for (var k = 0; k < 200; k++) {
        pcm[t + k] = (30000 * (1 - k / 200) * (k % 2 == 0 ? 1 : -1)).round();
      }
    }
    final bytes = Uint8List.view(pcm.buffer, 0, pcm.length * 2);
    final analyzer = AutomixAnalyzer.forTest(
      store: AutomixAnalysisStore(directory: await Directory.systemTemp.createTemp('b')),
      handler: (call) async => <String, dynamic>{
        'sampleRate': sr,
        'pcm': bytes,
        'decodedMs': 20000,
      },
    );
    final a = await analyzer.analyze(key: 'song2|h', url: 'http://x/y.mp3');
    expect(a, isNotNull);
    expect(a!.bpm, closeTo(120, 4));
    expect(a.usable, isTrue);
    expect((await analyzer.store.read('song2|h')), isNotNull);
  });

  Int16List clickTrack(int bpm, int seconds, {int sr = 48000}) {
    final pcm = Int16List(sr * seconds);
    final period = (sr * 60.0 / bpm).round();
    for (var t = 0; t + 200 < pcm.length; t += period) {
      for (var k = 0; k < 200; k++) {
        pcm[t + k] = (30000 * (1 - k / 200) * (k % 2 == 0 ? 1 : -1)).round();
      }
    }
    return pcm;
  }

  test('v2：带 durationMs 时解曲首 + 曲尾两个窗口，尾部首拍换算为整曲绝对秒', () async {
    const sr = 48000;
    final headBytes =
        Uint8List.view(clickTrack(120, 20).buffer, 0, sr * 20 * 2);
    final tailBytes =
        Uint8List.view(clickTrack(128, 25).buffer, 0, sr * 25 * 2);
    final startMsCalls = <int>[];
    final analyzer = AutomixAnalyzer.forTest(
      store: AutomixAnalysisStore(directory: await Directory.systemTemp.createTemp('g')),
      handler: (call) async {
        final args = call.arguments as Map;
        final startMs = (args['startMs'] as int?) ?? 0;
        startMsCalls.add(startMs);
        if (startMs == 0) {
          return <String, dynamic>{
            'sampleRate': sr,
            'pcm': headBytes,
            'decodedMs': 20000,
            'startMs': 0,
          };
        }
        return <String, dynamic>{
          'sampleRate': sr,
          'pcm': tailBytes,
          'decodedMs': 25000,
          // 原生按首帧 PTS 校准后的锚点（与请求的 100000 略有偏差）
          'startMs': 100000,
        };
      },
    );
    final a = await analyzer.analyze(
      key: 'songTail',
      url: 'http://x/y.mp3',
      durationMs: 125000,
    );
    expect(a, isNotNull);
    expect(startMsCalls, [0, 100000]);
    expect(a!.bpm, closeTo(120, 4));
    expect(a.tailBpm, closeTo(128, 4));
    expect(a.tailUsable, isTrue);
    expect(a.endingBpm, closeTo(a.tailBpm!, 1e-9));
    // 尾部窗口锚点 100.0s + 窗口内首拍（≈0）→ 整曲 100s 附近
    expect(a.tailFirstBeatSec!, closeTo(100.0, 0.1));
    // P1：曲首 / 曲尾能量曲线（0.5s 步长）、尾部曲线锚点随分析落盘
    expect(a.loudnessCurve, isNotNull);
    expect(a.loudnessCurve!.length, 40);
    expect(a.tailLoudnessCurve, isNotNull);
    expect(a.tailLoudnessCurve!.length, 50);
    expect(a.tailCurveStartSec, closeTo(100.0, 1.0));
    // 等幅 click track 没有淡出 / 没有小节重音 → 这两项为 null
    expect(a.fadeOutStartSec, isNull);
    expect(a.barPhase, isNull);
    expect(a.tailBarPhase, isNull);
    // 落盘版本为 v3，再问直接命中缓存（不再多解一次）
    expect(a.analysisVersion, kAutomixAnalysisVersion);
    final again = await analyzer.analyze(
      key: 'songTail',
      url: 'http://x/y.mp3',
      durationMs: 125000,
    );
    expect(again, isNotNull);
    expect(startMsCalls.length, 2);
  });

  test('曲长不足一个窗口 + 余量：不做尾部窗口，只解曲首', () async {
    const sr = 48000;
    final bytes =
        Uint8List.view(clickTrack(120, 20).buffer, 0, sr * 20 * 2);
    final startMsCalls = <int>[];
    final analyzer = AutomixAnalyzer.forTest(
      store: AutomixAnalysisStore(directory: await Directory.systemTemp.createTemp('g2')),
      handler: (call) async {
        startMsCalls.add(((call.arguments as Map)['startMs'] as int?) ?? 0);
        return <String, dynamic>{
          'sampleRate': sr,
          'pcm': bytes,
          'decodedMs': 20000,
          'startMs': 0,
        };
      },
    );
    final a = await analyzer.analyze(
      key: 'songShort', url: 'u', durationMs: 30000,
    );
    expect(a, isNotNull);
    expect(startMsCalls, [0]);
    expect(a!.tailBpm, isNull);
    expect(a.analysisVersion, kAutomixAnalysisVersion);
  });

  test('旧版 v1 缓存（有峰值、无 v 字段）重算一次补齐 v2，之后命中缓存', () async {
    const sr = 48000;
    final bytes =
        Uint8List.view(clickTrack(120, 20).buffer, 0, sr * 20 * 2);
    var decodeCalls = 0;
    final analyzer = AutomixAnalyzer.forTest(
      store: AutomixAnalysisStore(directory: await Directory.systemTemp.createTemp('h')),
      handler: (call) async {
        decodeCalls++;
        return <String, dynamic>{
          'sampleRate': sr,
          'pcm': bytes,
          'decodedMs': 20000,
          'startMs': 0,
        };
      },
    );
    await analyzer.store.write(AutomixAnalysis.fromJson(<String, dynamic>{
      'key': 'songV1', 'bpm': 120, 'confidence': 0.8, 'firstBeatSec': 0.1,
      'rhythmDensity': 0.4, 'loudnessDbfs': -12, 'windowMs': 25000,
      'analyzedAtMs': 1, 'peakDbfs': -1.2,
    })!);
    expect((await analyzer.cached('songV1'))!.analysisVersion, 1);
    final a = await analyzer.analyze(key: 'songV1', url: 'u');
    expect(a, isNotNull);
    expect(a!.analysisVersion, kAutomixAnalysisVersion);
    expect(decodeCalls, 1);
    await analyzer.analyze(key: 'songV1', url: 'u');
    expect(decodeCalls, 1, reason: 'v2 落盘后应命中缓存');
  });

  test('曲尾解码失败：主结果仍成功、tail 为 null、版本仍写 2 且不再重复重解', () async {
    const sr = 48000;
    final bytes =
        Uint8List.view(clickTrack(120, 20).buffer, 0, sr * 20 * 2);
    var calls = 0;
    final analyzer = AutomixAnalyzer.forTest(
      store: AutomixAnalysisStore(directory: await Directory.systemTemp.createTemp('i')),
      handler: (call) async {
        calls++;
        final startMs = ((call.arguments as Map)['startMs'] as int?) ?? 0;
        if (startMs > 0) throw PlatformException(code: 'DECODE_FAILED');
        return <String, dynamic>{
          'sampleRate': sr,
          'pcm': bytes,
          'decodedMs': 20000,
          'startMs': 0,
        };
      },
    );
    final a = await analyzer.analyze(
      key: 'sFailTail', url: 'u', durationMs: 125000,
    );
    expect(a, isNotNull);
    expect(a!.tailBpm, isNull);
    expect(a.tailUsable, isFalse);
    expect(a.analysisVersion, kAutomixAnalysisVersion);
    expect(calls, 2);
    final again = await analyzer.analyze(
      key: 'sFailTail', url: 'u', durationMs: 125000,
    );
    expect(again!.tailBpm, isNull);
    expect(calls, 2, reason: '版本 2 表示已尝试过，不应每次播放都重解');
  });

  test('只做过曲首的 v2 缓存（tailChecked=false）：带 durationMs 再问重算一次补曲尾', () async {
    const sr = 48000;
    final headBytes =
        Uint8List.view(clickTrack(120, 20).buffer, 0, sr * 20 * 2);
    final tailBytes =
        Uint8List.view(clickTrack(128, 25).buffer, 0, sr * 25 * 2);
    var calls = 0;
    final analyzer = AutomixAnalyzer.forTest(
      store: AutomixAnalysisStore(directory: await Directory.systemTemp.createTemp('j')),
      handler: (call) async {
        calls++;
        final startMs = ((call.arguments as Map)['startMs'] as int?) ?? 0;
        return <String, dynamic>{
          'sampleRate': sr,
          'pcm': startMs == 0 ? headBytes : tailBytes,
          'decodedMs': startMs == 0 ? 20000 : 25000,
          'startMs': startMs == 0 ? 0 : 100000,
        };
      },
    );
    // 只开音量均衡时（无 durationMs）只解曲首
    final first = await analyzer.analyze(key: 'sOnlyHead', url: 'u');
    expect(first, isNotNull);
    expect(first!.tailChecked, isFalse);
    expect(calls, 1);
    // 仍然无 durationMs：命中缓存，不重算
    await analyzer.analyze(key: 'sOnlyHead', url: 'u');
    expect(calls, 1);
    // 开启 AutoMix（带 durationMs）：重算一次补齐曲尾
    final filled = await analyzer.analyze(
      key: 'sOnlyHead', url: 'u', durationMs: 125000,
    );
    expect(filled, isNotNull);
    expect(filled!.tailChecked, isTrue);
    expect(filled.tailUsable, isTrue);
    expect(calls, 3, reason: '重算 = 曲首 + 曲尾两次解码');
    // 之后命中缓存
    await analyzer.analyze(key: 'sOnlyHead', url: 'u', durationMs: 125000);
    expect(calls, 3);
  });

  test('原生解码失败返回 null，且被记入失败抑制（不会每首重试）', () async {
    var attempts = 0;
    final analyzer = AutomixAnalyzer.forTest(
      store: AutomixAnalysisStore(directory: await Directory.systemTemp.createTemp('c')),
      handler: (call) async {
        attempts++;
        throw PlatformException(code: 'DECODE_FAILED');
      },
    );
    expect(await analyzer.analyze(key: 's3|h', url: 'u'), isNull);
    expect(await analyzer.analyze(key: 's3|h', url: 'u'), isNull);
    expect(attempts, 1);
  });

  test('同一 key 并发只解一次', () async {
    var attempts = 0;
    final analyzer = AutomixAnalyzer.forTest(
      store: AutomixAnalysisStore(directory: await Directory.systemTemp.createTemp('d')),
      handler: (call) async {
        attempts++;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        throw PlatformException(code: 'DECODE_FAILED');
      },
    );
    final rs = await Future.wait([
      analyzer.analyze(key: 's4|h', url: 'u'),
      analyzer.analyze(key: 's4|h', url: 'u'),
    ]);
    expect(rs, [null, null]);
    expect(attempts, 1);
  });

  test('url 为空时直接跳过：不发起解码，也不记入失败抑制', () async {
    // 回归：队列里「下一首」的播放地址是懒解析的，起播时为空。
    // 早期实现会把它当真实失败 → 每首歌都白跑一次解码并报 BAD_ARGS。
    var attempts = 0;
    final analyzer = AutomixAnalyzer.forTest(
      store: AutomixAnalysisStore(directory: await Directory.systemTemp.createTemp('e')),
      handler: (call) async {
        attempts++;
        throw PlatformException(code: 'DECODE_FAILED');
      },
    );
    expect(await analyzer.analyze(key: 's5', url: ''), isNull);
    expect(attempts, 0, reason: '空地址不应发起解码');
    // 地址就绪后必须还能正常分析（说明没被 _failedKeys 永久拦掉）
    expect(await analyzer.analyze(key: 's5', url: 'u'), isNull);
    expect(attempts, 1);
  });

  test('cached 只读缓存，不触发解码', () async {
    var attempts = 0;
    final analyzer = AutomixAnalyzer.forTest(
      store: AutomixAnalysisStore(directory: await Directory.systemTemp.createTemp('f')),
      handler: (call) async {
        attempts++;
        return null;
      },
    );
    expect(await analyzer.cached('missing'), isNull);
    expect(attempts, 0);
    await analyzer.store.write(AutomixAnalysis(
      key: 'hit', bpm: 128, confidence: 0.9, firstBeatSec: 0,
      rhythmDensity: 0.6, loudnessDbfs: -10, windowMs: 25000, analyzedAtMs: 2,
    ));
    expect((await analyzer.cached('hit'))!.bpm, closeTo(128, 1e-9));
    expect(attempts, 0);
  });

  test('缓存键只依赖 songId：CDN 签名轮换不会导致未命中', () {
    // 回归：早期把带时效签名的播放地址纳入键 → 每次解析 url 都不同 → 永不命中。
    expect(buildAutomixKey(songId: 'abc'), 'abc');
    expect(buildAutomixKey(songId: 'abc'), buildAutomixKey(songId: 'abc'));
  });
}
