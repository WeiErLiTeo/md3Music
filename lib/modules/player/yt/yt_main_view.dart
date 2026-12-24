import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:m3e_core/m3e_core.dart';
import 'package:provider/provider.dart';
import 'package:video_player/video_player.dart';

import '../../../core/build_flags.dart';
import '../../../core/layout/display_space.dart';
import '../../../core/services/audio_service.dart';
import '../../../core/services/wakelock_service.dart';
import '../../../core/utils/app_haptics.dart';
import '../../../core/utils/app_toast.dart';
import '../../../core/utils/artwork_color_extractor.dart';
import '../../../data/models/mv_models.dart';
import '../../../data/models/song.dart';
import '../../../data/repositories/settings_repository.dart';
import '../../../providers/favorites_provider.dart';
import '../../../providers/kugou_provider.dart';
import '../../../providers/local_favorites_provider.dart';
import '../../../providers/player_provider.dart';
import '../../../services/kugou_api/kugou_api_client.dart';
import '../../../services/kugou_api/kugou_models.dart';
import '../../../widgets/add_to_playlist_dialog.dart';
import '../../../widgets/ai_recommend_sheet.dart';
import '../../../widgets/depth_cover_host.dart';
import '../../../widgets/dynamic_cover_view.dart';
import '../../../widgets/marquee_text.dart';
import '../../../widgets/playback_hint_pills.dart';
import '../../../widgets/player_artwork_image.dart'
    show
        PlayerArtworkImage,
        isPlayerArtworkReady,
        preloadPlayerArtwork,
        prewarmPlayerArtworkTexture;
import '../../../widgets/player_seek_bar.dart';
import '../../sheet/song_sheet_sheet.dart';
import '../../sound/sounds_page.dart';
import '../comments_view.dart';
import '../cover_switch_physics.dart';
import '../dlna_cast_sheet.dart';
import '../lyric_flight_batcher.dart';
import '../mv_player_page.dart';
import '../player_cover_morph_layer.dart';
import '../player_cover_shadow.dart';
import '../player_page_role.dart';
import '../player_video_active.dart';
import '../sleep_timer_sheet.dart';
import '../widgets/cover_flip_crossfade.dart';
import '../widgets/cover_switch_pager.dart';
import '../widgets/play_pause_morph_icon.dart';
import '../widgets/song_danmaku_host.dart';
import '../widgets/title_switch_fade.dart';
import 'yt_lyrics_drawer.dart' show YtLyricsCache;
import 'yt_more_menu.dart';

class YtMainView extends StatefulWidget {
  /// 缓存每首歌是否存在可用 MV（key = albumAudioId）
  static final Map<String, MvInfo?> _mvInfoCache = <String, MvInfo?>{};

  /// 缓存已加入「默认收藏」歌单的歌曲 hash（小写）与记录 fileId
  static final Set<String> _defaultCollectionHashes = <String>{};
  static final Map<String, int> _defaultCollectionFileIds = <String, int>{};
  static Map<String, dynamic>? _cachedDefaultCollectionPlaylist;
  static bool _defaultCollectionSynced = false;
  static bool _syncingDefaultCollection = false;

  final Song song;
  final bool dockMode;
  final Animation<double> lyricsExpansion;
  final AnimationController? queueController;
  final Animation<double>? commentsExpansion;
  final Animation<double>? artistExpansion;
  final Animation<double>? songInfoExpansion;
  final Animation<double>? actionExpansion;
  final VoidCallback onCollapse;
  final VoidCallback onOpenLyrics;
  final VoidCallback? onOpenComments;
  final VoidCallback? onOpenArtist;
  final VoidCallback? onOpenSongInfo;
  final VoidCallback? onOpenSave;
  final VoidCallback? onOpenSheet;
  final VoidCallback? onOpenSound;
  final ValueChanged<Rect>? onCoverRectMeasured;
  final void Function(Route<dynamic>)? onPushPage;
  final void Function(Route<dynamic>)? onDismissAndPush;
  final GestureDragStartCallback? onDragStart;
  final GestureDragUpdateCallback? onDragUpdate;
  final GestureDragEndCallback? onDragEnd;
  final GestureDragCancelCallback? onDragCancel;
  final void Function(bool isVideoMode, VideoPlayerController? controller)?
  onVideoStateChanged;

  const YtMainView({
    super.key,
    required this.song,
    this.dockMode = false,
    required this.lyricsExpansion,
    this.queueController,
    this.commentsExpansion,
    this.artistExpansion,
    this.songInfoExpansion,
    this.actionExpansion,
    required this.onCollapse,
    required this.onOpenLyrics,
    this.onOpenComments,
    this.onOpenArtist,
    this.onOpenSongInfo,
    this.onOpenSave,
    this.onOpenSheet,
    this.onOpenSound,
    this.onCoverRectMeasured,
    this.onPushPage,
    this.onDismissAndPush,
    this.onDragStart,
    this.onDragUpdate,
    this.onDragEnd,
    this.onDragCancel,
    this.onVideoStateChanged,
  });

  @override
  State<YtMainView> createState() => _YtMainViewState();
}

class _YtMainViewState extends State<YtMainView>
    with TickerProviderStateMixin {
  final GlobalKey<CoverSwitchPagerState> _coverPagerKey =
      GlobalKey<CoverSwitchPagerState>();
  PlayerProvider? _playerProvider;
  String? _lastSongId;
  int? _lastPagerIndex;
  int _coverFlipDirection = 1;
  bool _suppressCoverFlip = false;
  Timer? _neighborPrewarmTimer;
  Timer? _initPostFlightTimer;
  late final LyricFlightBatcher _flightBatcher;
  bool _isDragOverlay = false;
  bool _initialWorkScheduled = false;
  double _lastMeasuredCoverSide = 300.0;
  double _lastDpr = 2.75;

  /// 拖动进度条前是否正在播放（修复点击/拖动时间轴导致歌曲暂停的 Bug）
  bool _wasPlayingBeforeDrag = false;
  int? _activeSeekSession;
  bool _isSeekingVideo = false;
  bool _lastVideoPlayingState = false;
  DateTime? _lastSongSwitchAt;

  /// 缓冲时进度条呼吸脉冲动画控制器
  late final AnimationController _bufferingPulseController;

  /// 内部兜底队列动画控制器（当父级未传入 queueController 时使用）
  AnimationController? _internalQueueController;
  AnimationController get _queueCtrl =>
      widget.queueController ?? _internalQueueController!;
  Animation<double> get _commentsAnim =>
      widget.commentsExpansion ?? const AlwaysStoppedAnimation<double>(0.0);
  Animation<double> get _artistAnim =>
      widget.artistExpansion ?? const AlwaysStoppedAnimation<double>(0.0);
  Animation<double> get _songInfoAnim =>
      widget.songInfoExpansion ?? const AlwaysStoppedAnimation<double>(0.0);
  Animation<double> get _actionAnim =>
      widget.actionExpansion ?? const AlwaysStoppedAnimation<double>(0.0);

  // ============== 顶栏「音频 / 视频」原地 MV 切换状态 ==============
  String? _probedAlbumAudioId;
  MvInfo? _currentMvInfo;
  bool _isVideoMode = false;
  bool _videoLoading = false;
  String? _videoError;
  VideoPlayerController? _videoController;
  List<MvQuality> _mvQualities = const [];
  int _mvQualityIndex = 0;
  String? _currentVideoUrl;
  bool _enteredVideoActive = false;
  bool _mvControlsVisible = true;
  Timer? _mvControlsHideTimer;
  bool _handlingMvCompletion = false;
  bool _autoReenterVideoOnNextSong = false;
  Timer? _songSwitchDeferTimer;
  bool _dynamicCoverReady = true;

  // ============== 「默认收藏」歌单状态与点赞/收藏点击动效计数 ==============
  bool _defaultStarred = false;
  bool _togglingDefaultStar = false;
  int _likeBurstTrigger = 0;
  int _collectBurstTrigger = 0;

  @override
  void initState() {
    super.initState();
    final initialResolved = YtMoreMenu.resolveMatchedSong(widget.song);
    _defaultStarred = _isSongInDefaultCollection(widget.song, initialResolved);
    _bufferingPulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 850),
    );
    if (widget.queueController == null) {
      _internalQueueController = AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 340),
        reverseDuration: const Duration(milliseconds: 280),
      );
    }
    _flightBatcher = LyricFlightBatcher(isHostMounted: () => mounted);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isDragOverlay = PlayerPageRole.of(context) == PlayerPageRole.dragOverlay;
    final player = context.read<PlayerProvider>();
    if (_playerProvider != player) {
      _playerProvider?.removeListener(_onPlayerChanged);
      _playerProvider = player;
      _lastSongId = player.currentSong?.id;
      _lastPagerIndex = player.currentIndex;
      _playerProvider?.addListener(_onPlayerChanged);
    }
    if (!_isDragOverlay && !_initialWorkScheduled) {
      _initialWorkScheduled = true;
      final initialSong = widget.song;
      // 延迟过转场启动与落位帧，避免点开或拖开播放页收尾阶段与网络探测/图片解码争抢主线程
      _initPostFlightTimer = Timer(const Duration(milliseconds: 80), () {
        if (!mounted) return;
        _flightBatcher.schedule(() {
          if (!mounted) return;
          _initPostFlightTimer = Timer(const Duration(milliseconds: 120), () {
            if (!mounted) return;
            _syncSongCapabilities(initialSong);
            final kugouProvider = context.read<KugouProvider>();
            unawaited(YtLyricsCache.prewarm(initialSong, kugouProvider));
          });
          _scheduleNeighborPrewarm(delay: const Duration(milliseconds: 560));
        });
      });
    }
  }

  @override
  void didUpdateWidget(covariant YtMainView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.song.id != oldWidget.song.id ||
        widget.song.albumAudioId != oldWidget.song.albumAudioId ||
        widget.song.artworkUri != oldWidget.song.artworkUri) {
      final resolved = YtMoreMenu.resolveMatchedSong(widget.song);
      _defaultStarred = _isSongInDefaultCollection(widget.song, resolved);
      if (!_isDragOverlay &&
          widget.song.albumAudioId != oldWidget.song.albumAudioId) {
        final nextSong = widget.song;
        _flightBatcher.schedule(() {
          if (!mounted) return;
          _syncSongCapabilities(
            nextSong,
            autoEnterVideoIfAvailable: _isVideoMode,
          );
        });
      }
    }
  }

  @override
  void dispose() {
    _initPostFlightTimer?.cancel();
    _neighborPrewarmTimer?.cancel();
    _songSwitchDeferTimer?.cancel();
    _flightBatcher.dispose();
    _disposeVideoController(resumeAudio: false);
    _bufferingPulseController.dispose();
    _internalQueueController?.dispose();
    _playerProvider?.removeListener(_onPlayerChanged);
    super.dispose();
  }

  bool _isSongInDefaultCollection(Song rawSong, Song resolvedSong) {
    final rawHash = rawSong.id.toLowerCase();
    final resolvedHash = resolvedSong.id.toLowerCase();
    return YtMainView._defaultCollectionHashes.contains(rawHash) ||
        YtMainView._defaultCollectionHashes.contains(resolvedHash);
  }

  void _syncSongCapabilities(
    Song rawSong, {
    bool autoEnterVideoIfAvailable = false,
  }) {
    final resolved = YtMoreMenu.resolveMatchedSong(rawSong);
    _defaultStarred = _isSongInDefaultCollection(rawSong, resolved);
    unawaited(_ensureDefaultCollectionSynced());

    final albumAudioId = resolved.albumAudioId;
    if (albumAudioId == _probedAlbumAudioId && !autoEnterVideoIfAvailable) {
      return;
    }
    _probedAlbumAudioId = albumAudioId;

    if (_isVideoMode && !autoEnterVideoIfAvailable) {
      _exitVideoMode(resumeAudio: false);
    }

    if (albumAudioId == null || albumAudioId.isEmpty) {
      if (mounted && _currentMvInfo != null) {
        setState(() => _currentMvInfo = null);
      }
      if (autoEnterVideoIfAvailable) {
        _exitVideoMode(resumeAudio: true);
      }
      return;
    }

    if (YtMainView._mvInfoCache.containsKey(albumAudioId)) {
      final cachedInfo = YtMainView._mvInfoCache[albumAudioId];
      if (mounted) {
        if (_currentMvInfo != cachedInfo) {
          setState(() => _currentMvInfo = cachedInfo);
        }
        if (autoEnterVideoIfAvailable) {
          if (cachedInfo != null && cachedInfo.hasMv) {
            unawaited(_enterVideoMode(resolved, forceReload: true));
          } else {
            _exitVideoMode(resumeAudio: true);
          }
        }
      }
      return;
    }

    _currentMvInfo = null;
    KugouApiClient()
        .getMvByAlbumAudioId(albumAudioId)
        .then((info) {
          final validInfo = (info != null && info.hasMv) ? info : null;
          YtMainView._mvInfoCache[albumAudioId] = validInfo;
          if (!mounted || _probedAlbumAudioId != albumAudioId) return;
          if (_currentMvInfo != validInfo) {
            setState(() {
              _currentMvInfo = validInfo;
            });
          }
          if (autoEnterVideoIfAvailable) {
            if (validInfo != null) {
              unawaited(_enterVideoMode(resolved, forceReload: true));
            } else {
              _exitVideoMode(resumeAudio: true);
            }
          }
        })
        .catchError((_) {
          if (mounted &&
              _probedAlbumAudioId == albumAudioId &&
              autoEnterVideoIfAvailable) {
            _exitVideoMode(resumeAudio: true);
          }
        });
  }

  bool get _hasMv => _currentMvInfo != null && _currentMvInfo!.hasMv;

  Future<void> _enterVideoMode(
    Song resolvedSong, {
    bool forceReload = false,
  }) async {
    if (!_hasMv) {
      showToast('当前歌曲暂无 MV 视频');
      return;
    }
    if (_isVideoMode && !forceReload) return;
    AppHaptics.lightImpact(HapticCategory.control);

    final player = context.read<PlayerProvider>();
    if (player.isPlaying) {
      player.pause();
    }
    if (!_enteredVideoActive) {
      enterVideoPlayback();
      _enteredVideoActive = true;
    }

    setState(() {
      _isVideoMode = true;
      _videoLoading = true;
      _videoError = null;
    });
    _notifyVideoState();

    final mvInfo = _currentMvInfo!;
    final api = KugouApiClient();
    String? mvId = mvInfo.mvId;
    String? targetHash = mvInfo.hash;

    try {
      if (mvId != null && mvId.isNotEmpty) {
        final detail = await api.getVideoDetail(mvId);
        if (!mounted || !_isVideoMode) return;
        if (detail != null && detail.qualities.isNotEmpty) {
          _mvQualities = detail.qualities;
          _mvQualityIndex = _mvQualities.length - 1;
          targetHash = _mvQualities[_mvQualityIndex].hash;
        }
      }
      if (targetHash == null || targetHash.isEmpty) {
        if (mounted && _isVideoMode) {
          setState(() {
            _videoLoading = false;
            _videoError = '无法获取 MV 视频信息';
          });
        }
        return;
      }
      final url = await api.getVideoUrl(targetHash);
      if (!mounted || !_isVideoMode) return;
      if (url == null || url.isEmpty) {
        setState(() {
          _videoLoading = false;
          _videoError = '无法获取 MV 播放地址';
        });
        return;
      }
      await _startInlineVideo(url);
    } catch (_) {
      if (mounted && _isVideoMode) {
        setState(() {
          _videoLoading = false;
          _videoError = 'MV 加载失败';
        });
      }
    }
  }

  Future<void> _startInlineVideo(String url, {Duration? startAt}) async {
    final old = _videoController;
    _videoController = null;
    old?.removeListener(_onInlineVideoTick);
    unawaited(old?.dispose());
    _notifyVideoState();

    _currentVideoUrl = url;
    _handlingMvCompletion = false;
    final ctrl = VideoPlayerController.networkUrl(
      Uri.parse(url),
      videoPlayerOptions: VideoPlayerOptions(allowBackgroundPlayback: true),
    );
    _videoController = ctrl;
    try {
      await ctrl.initialize();
      if (!mounted || !_isVideoMode || _videoController != ctrl) {
        await ctrl.dispose();
        return;
      }
      if (startAt != null && startAt > Duration.zero) {
        await ctrl.seekTo(startAt);
      }
      final loopOne = _playerProvider?.loopMode == AppLoopMode.one;
      await ctrl.setLooping(loopOne);
      if (_playerProvider?.isPlaying ?? false) {
        _playerProvider?.pause();
      }
      ctrl.addListener(_onInlineVideoTick);
      await ctrl.play();
      _lastVideoPlayingState = true;
      WakelockService.instance.setVideoPlaying(true);
      if (mounted) {
        setState(() {
          _videoLoading = false;
          _videoError = null;
        });
        _notifyVideoState();
        _showMvControlsTemporarily();
      }
    } catch (_) {
      if (mounted && _videoController == ctrl) {
        setState(() {
          _videoLoading = false;
          _videoError = '视频解码初始化失败';
        });
      }
    }
  }

  void _showMvControlsTemporarily() {
    _mvControlsHideTimer?.cancel();
    if (mounted) {
      setState(() => _mvControlsVisible = true);
    }
    _mvControlsHideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _isVideoMode) {
        setState(() => _mvControlsVisible = false);
      }
    });
  }

  void _onTapMvArea() {
    if (_mvControlsVisible) {
      _mvControlsHideTimer?.cancel();
      setState(() => _mvControlsVisible = false);
    } else {
      _showMvControlsTemporarily();
    }
  }

  Future<void> _switchMvQuality(int index) async {
    if (index < 0 ||
        index >= _mvQualities.length ||
        index == _mvQualityIndex ||
        _videoLoading) {
      return;
    }
    final pos = _videoController?.value.position ?? Duration.zero;
    setState(() {
      _mvQualityIndex = index;
      _videoLoading = true;
    });
    final hash = _mvQualities[index].hash;
    final url = await KugouApiClient().getVideoUrl(hash);
    if (!mounted || !_isVideoMode) return;
    if (url != null && url.isNotEmpty) {
      await _startInlineVideo(url, startAt: pos);
    } else {
      setState(() => _videoLoading = false);
      showToast('切换清晰度失败');
    }
  }

  void _onInlineVideoTick() {
    if (!mounted || !_isVideoMode) return;
    final ctrl = _videoController;
    if (ctrl == null) return;
    final val = ctrl.value;
    if (val.isPlaying != _lastVideoPlayingState) {
      _lastVideoPlayingState = val.isPlaying;
      WakelockService.instance.setVideoPlaying(val.isPlaying);
    }
    if (val.isInitialized &&
        !_videoLoading &&
        !_isSeekingVideo &&
        !_handlingMvCompletion &&
        !val.isLooping &&
        val.duration > const Duration(seconds: 1) &&
        val.position >= val.duration - const Duration(milliseconds: 250) &&
        !val.isPlaying) {
      _handlingMvCompletion = true;
      final player = _playerProvider;
      if (player != null) {
        if (player.loopMode == AppLoopMode.one) {
          ctrl.seekTo(Duration.zero).then((_) => ctrl.play()).whenComplete(() {
            _handlingMvCompletion = false;
          });
        } else if (player.loopMode == AppLoopMode.off &&
            player.currentIndex >= player.playlist.length - 1) {
          // 列表不循环且已到最后一首：停留在末尾，不再循环切歌
          _handlingMvCompletion = false;
        } else {
          _autoReenterVideoOnNextSong = true;
          player.next().whenComplete(() {
            _handlingMvCompletion = false;
          });
        }
      } else {
        _handlingMvCompletion = false;
      }
    }
  }

  void _notifyVideoState() {
    if (!mounted) return;
    widget.onVideoStateChanged?.call(_isVideoMode, _videoController);
  }

  void _exitVideoMode({bool resumeAudio = true}) {
    if (!_isVideoMode && _videoController == null) return;
    AppHaptics.lightImpact(HapticCategory.control);
    _disposeVideoController(resumeAudio: resumeAudio);
    if (mounted) {
      setState(() {
        _isVideoMode = false;
        _videoLoading = false;
        _videoError = null;
      });
      _notifyVideoState();
    }
  }

  void _disposeVideoController({required bool resumeAudio}) {
    _mvControlsHideTimer?.cancel();
    _mvControlsHideTimer = null;
    final ctrl = _videoController;
    _videoController = null;
    ctrl?.removeListener(_onInlineVideoTick);
    if (ctrl != null) {
      unawaited(ctrl.dispose());
    }
    WakelockService.instance.setVideoPlaying(false);
    if (_enteredVideoActive) {
      exitVideoPlayback();
      _enteredVideoActive = false;
    }
    if (resumeAudio) {
      try {
        _playerProvider?.resume();
      } catch (_) {}
    }
  }

  void _onPlayerChanged() {
    if (!mounted) return;
    final player = _playerProvider;
    if (player == null) return;

    // 同步单曲循环状态至内嵌 MV 播放器
    final ctrl = _videoController;
    if (_isVideoMode && ctrl != null && ctrl.value.isInitialized) {
      final shouldLoop = player.loopMode == AppLoopMode.one;
      if (ctrl.value.isLooping != shouldLoop) {
        unawaited(ctrl.setLooping(shouldLoop));
      }
    }

    final song = player.currentSong;
    final slideDirection = coverSlideDirectionForIndexChange(
      fromIndex: _lastPagerIndex ?? player.currentIndex,
      toIndex: player.currentIndex,
      playlistLength: player.playlist.length,
    );
    _lastPagerIndex = player.currentIndex;
    if (song != null && song.id != _lastSongId) {
      _lastSongId = song.id;
      _lastSongSwitchAt = DateTime.now();
      final bool shouldAutoPlayMv = _isVideoMode || _autoReenterVideoOnNextSong;
      _autoReenterVideoOnNextSong = false;
      if (shouldAutoPlayMv) {
        // 切歌但希望保持 MV 模式：立即压制背景音频起播，并探测新歌 MV
        if (player.isPlaying) {
          player.pause();
        }
        _syncSongCapabilities(song, autoEnterVideoIfAvailable: true);
      } else {
        if (_isVideoMode) {
          _exitVideoMode(resumeAudio: false);
        }
        _dynamicCoverReady = false;
        _songSwitchDeferTimer?.cancel();
        _songSwitchDeferTimer = Timer(const Duration(milliseconds: 280), () {
          if (!mounted) return;
          setState(() => _dynamicCoverReady = true);
          if (!_isDragOverlay) {
            _syncSongCapabilities(song, autoEnterVideoIfAvailable: false);
            unawaited(
              YtLyricsCache.prewarm(song, context.read<KugouProvider>()),
            );
          }
        });
      }
      if (slideDirection != 0) {
        _coverFlipDirection = slideDirection;
      }
      final pager = _coverPagerKey.currentState;
      if (pager != null && pager.hasPendingCommit) {
        // 手指横滑已将相邻封面推入视口中央：用 rebase 无缝归位，本次切歌不再叠加 3D 翻转
        _suppressCoverFlip = true;
        pager.rebase(slideDirection);
      } else {
        // 按钮切歌 / 自动切歌：保持 pager 静止归零，统一由 CoverFlipCrossfade 执行 3D 翻转动画，
        // 避免横向滑动与 3D 翻转同时叠加导致掉帧
        _suppressCoverFlip = false;
        pager?.resetToIdle();
      }
      // 错峰后移邻居预热：避开当前 300ms 翻转动画窗口，提前将前后曲目的 1080p 封面
      // 按同键 ResizeImage 档位解码并预上传 GPU 纹理，下次切歌直接 0ms 内存命中
      _scheduleNeighborPrewarm();
    } else if (_isVideoMode && player.isPlaying) {
      final switchAt = _lastSongSwitchAt;
      final isJustSwitched =
          switchAt != null &&
          DateTime.now().difference(switchAt) <
              const Duration(milliseconds: 1600);
      if (_videoLoading || isJustSwitched) {
        // 切歌或 MV 正在加载期间，音频引擎异步解析完自动起播：静默压制音频，不退出 MV 模式
        player.pause();
      } else {
        // 当处于稳定 MV 模式时，若用户在播放列表或迷你栏主动触发了音频播放，退出 MV 模式避免双声道混音
        _exitVideoMode(resumeAudio: false);
      }
    }
  }

  /// 错峰预热相邻曲目封面（400p 背景图 + 1080p 主封面同键 ResizeImage 解码与 GPU 纹理上传）
  void _scheduleNeighborPrewarm({
    Duration delay = const Duration(milliseconds: 520),
  }) {
    if (_isDragOverlay) return;
    _neighborPrewarmTimer?.cancel();
    _neighborPrewarmTimer = Timer(delay, () {
      if (!mounted) return;
      final player = _playerProvider;
      if (player == null || player.playlist.length < 2) return;
      final side = _lastMeasuredCoverSide > 0 ? _lastMeasuredCoverSide : 300.0;
      final dpr = _lastDpr > 0 ? _lastDpr : 2.75;
      for (final delta in const <int>[-1, 1, 2]) {
        final neighbor = _pagerNeighborSong(player, delta);
        if (neighbor == null) continue;
        final base = YtMoreMenu.resolveMatchedSongBase(neighbor);
        preloadPlayerArtwork(base.artworkUri);
        if (base.artworkUri != null && base.artworkUri!.isNotEmpty) {
          unawaited(ArtworkColorExtractor.loadPalette(base.artworkUri!));
        }
        final resolved = YtMoreMenu.resolveMatchedSong(neighbor);
        unawaited(
          prewarmPlayerArtworkTexture(
            artworkUri: resolved.artworkUri,
            settledLogicalWidth: side,
            devicePixelRatio: dpr,
          ),
        );
      }
    });
  }

  Song? _pagerNeighborSong(PlayerProvider player, int delta) {
    final list = player.playlist;
    if (list.length < 2) return null;
    final index = player.currentIndex + delta;
    if (index < 0) {
      return player.loopMode == AppLoopMode.all ? list[list.length - 1] : null;
    }
    if (index >= list.length) {
      return player.loopMode == AppLoopMode.all ? list[0] : null;
    }
    return list[index];
  }

  void _onCoverPagerCommit(CoverSwitchIntent intent) {
    AppHaptics.click(HapticCategory.transport);
    final player = context.read<PlayerProvider>();
    switch (intent) {
      case CoverSwitchIntent.previous:
        player.previous();
      case CoverSwitchIntent.next:
        player.next();
    }
  }

  // ============== 「默认收藏」歌单云端同步与一键收藏/取消逻辑 ==============
  Future<Map<String, dynamic>?> _findDefaultCollectionPlaylist(
    KugouApiClient api,
  ) async {
    if (YtMainView._cachedDefaultCollectionPlaylist != null) {
      return YtMainView._cachedDefaultCollectionPlaylist;
    }
    final resp = await api.getUserPlaylist(pagesize: 50);
    if (resp == null) return null;
    final data = resp['data'];
    List<dynamic> rawPlaylists = [];
    if (data is List) {
      rawPlaylists = data;
    } else if (data is Map) {
      rawPlaylists = data['info'] ?? data['list'] ?? data['special_list'] ?? [];
    }
    for (final item in rawPlaylists) {
      if (item is! Map<String, dynamic>) continue;
      final brief = KugouPlaylistBrief.fromJson(item);
      if (brief.name == '默认收藏' || item['is_def'] == 1) {
        final resolved = <String, dynamic>{
          'name': brief.name.isEmpty ? '默认收藏' : brief.name,
          'listid': brief.listId.isEmpty ? brief.id : brief.listId,
          'global_collection_id': brief.globalCollectionId,
          ...item,
        };
        YtMainView._cachedDefaultCollectionPlaylist = resolved;
        return resolved;
      }
    }
    return null;
  }

  Future<void> _ensureDefaultCollectionSynced() async {
    if (YtMainView._defaultCollectionSynced ||
        YtMainView._syncingDefaultCollection) {
      return;
    }
    final api = KugouApiClient();
    if (!api.isLoggedIn) return;
    YtMainView._syncingDefaultCollection = true;
    try {
      final defaultPlaylist = await _findDefaultCollectionPlaylist(api);
      if (defaultPlaylist == null) return;
      final listid = defaultPlaylist['listid']?.toString() ?? '';
      if (listid.isNotEmpty) {
        const int pageSize = 200;
        for (int page = 1; page <= 25; page++) {
          final r = await api.getPlaylistSongsByListid(
            listid: listid,
            page: page,
            pagesize: pageSize,
          );
          if (r == null) break;
          for (final s in r.songs) {
            final h = s.hash.toLowerCase();
            if (h.isNotEmpty) {
              YtMainView._defaultCollectionHashes.add(h);
              if (s.fileId != null && s.fileId! > 0) {
                YtMainView._defaultCollectionFileIds[h] = s.fileId!;
              }
            }
          }
          if (r.songs.length < pageSize) break;
        }
      } else {
        final gid = defaultPlaylist['global_collection_id']?.toString() ?? '';
        if (gid.isNotEmpty) {
          final r = await api.getPlaylistSongs(gid, pagesize: 500);
          if (r != null) {
            for (final s in r.songs) {
              final h = s.hash.toLowerCase();
              if (h.isNotEmpty) {
                YtMainView._defaultCollectionHashes.add(h);
                if (s.fileId != null && s.fileId! > 0) {
                  YtMainView._defaultCollectionFileIds[h] = s.fileId!;
                }
              }
            }
          }
        }
      }
      YtMainView._defaultCollectionSynced = true;
      if (mounted) {
        final resolved = YtMoreMenu.resolveMatchedSong(widget.song);
        final starred = _isSongInDefaultCollection(widget.song, resolved);
        if (starred != _defaultStarred) {
          setState(() => _defaultStarred = starred);
        }
      }
    } catch (_) {
    } finally {
      YtMainView._syncingDefaultCollection = false;
    }
  }

  Future<String> _resolveDefaultCollectionFileId(
    KugouApiClient api,
    String listid,
    Song resolvedSong,
  ) async {
    final hash = resolvedSong.id.toLowerCase();
    final rawHash = widget.song.id.toLowerCase();
    final cached =
        YtMainView._defaultCollectionFileIds[hash] ??
        YtMainView._defaultCollectionFileIds[rawHash];
    if (cached != null && cached > 0) return cached.toString();

    const int pageSize = 200;
    final first = await api.getPlaylistSongsByListid(
      listid: listid,
      page: 1,
      pagesize: pageSize,
      noCache: true,
    );
    if (first != null) {
      for (final s in first.songs) {
        final h = s.hash.toLowerCase();
        if ((h == hash || h == rawHash) && s.fileId != null && s.fileId! > 0) {
          return s.fileId.toString();
        }
      }
      final lastPage = (first.total + pageSize - 1) ~/ pageSize;
      if (lastPage > 1) {
        final last = await api.getPlaylistSongsByListid(
          listid: listid,
          page: lastPage,
          pagesize: pageSize,
          noCache: true,
        );
        if (last != null) {
          for (final s in last.songs) {
            final h = s.hash.toLowerCase();
            if ((h == hash || h == rawHash) &&
                s.fileId != null &&
                s.fileId! > 0) {
              return s.fileId.toString();
            }
          }
        }
      }
    }
    if (resolvedSong.fileId != null && resolvedSong.fileId! > 0) {
      return resolvedSong.fileId.toString();
    }
    return resolvedSong.id;
  }

  Future<void> _toggleDefaultCollection(Song resolvedSong) async {
    if (_togglingDefaultStar) return;
    final api = KugouApiClient();
    if (!api.isLoggedIn) {
      showToast('请先登录酷狗账号以使用默认收藏歌单');
      return;
    }
    setState(() => _togglingDefaultStar = true);
    try {
      final defaultPlaylist = await _findDefaultCollectionPlaylist(api);
      if (!mounted) return;
      if (defaultPlaylist == null) {
        showToast('未找到「默认收藏」歌单，请从右侧「保存」选择歌单');
        return;
      }
      final hash = resolvedSong.id.toLowerCase();
      final rawHash = widget.song.id.toLowerCase();
      final listid = defaultPlaylist['listid']?.toString() ?? '';

      if (_defaultStarred) {
        if (listid.isNotEmpty) {
          final fileId = await _resolveDefaultCollectionFileId(
            api,
            listid,
            resolvedSong,
          );
          await api.deletePlaylistTracks(listid, fileId);
        }
        if (!mounted) return;
        setState(() {
          _defaultStarred = false;
          YtMainView._defaultCollectionHashes.remove(hash);
          YtMainView._defaultCollectionHashes.remove(rawHash);
          YtMainView._defaultCollectionFileIds.remove(hash);
          YtMainView._defaultCollectionFileIds.remove(rawHash);
        });
        showToast('已从「默认收藏」移除');
      } else {
        setState(() {
          _defaultStarred = true;
          _collectBurstTrigger++;
          YtMainView._defaultCollectionHashes.add(hash);
          YtMainView._defaultCollectionHashes.add(rawHash);
        });
        await addSongToPlaylist(resolvedSong, defaultPlaylist);
      }
    } finally {
      if (mounted) {
        setState(() => _togglingDefaultStar = false);
      }
    }
  }

  // ============== 「接下来播放」队列抽屉全屏展开控制（1:1 复刻歌词展开动画） ==============
  void _openQueue() {
    AppHaptics.lightImpact(HapticCategory.control);
    _queueCtrl.animateTo(
      1.0,
      duration: const Duration(milliseconds: 340),
      curve: Curves.easeOutCubic,
    );
  }

  void _closeQueue() {
    AppHaptics.lightImpact(HapticCategory.control);
    _queueCtrl.animateBack(
      0.0,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeInCubic,
    );
  }

  void _onQueueDragUpdate(DragUpdateDetails details) {
    final screenH = MediaQuery.sizeOf(context).height;
    final range = (screenH * 0.72).clamp(200.0, 900.0);
    final dy = toDisplaySpaceDelta(context, details.delta).dy;
    _queueCtrl.stop();
    _queueCtrl.value = (_queueCtrl.value - dy / range).clamp(0.0, 1.0);
  }

  void _onQueueDragEnd(DragEndDetails details) {
    final v = details.primaryVelocity ?? 0.0;
    if (v < -400.0) {
      _openQueue();
    } else if (v > 400.0) {
      _closeQueue();
    } else if (_queueCtrl.value >= 0.5) {
      _openQueue();
    } else {
      _closeQueue();
    }
  }

  @override
  Widget build(BuildContext context) {
    final song = widget.song;
    final isOnline = song.isOnline;
    final isFavorited = isOnline
        ? context.select<FavoritesProvider, bool>((p) => p.isFavorite(song.id))
        : context.select<LocalFavoritesProvider, bool>(
            (p) => p.isFavorite(song.id),
          );

    final resolvedSong = YtMoreMenu.resolveMatchedSong(song);
    final mediaPadding = MediaQuery.paddingOf(context);
    final safeTop = mediaPadding.top;
    final safeBottom = mediaPadding.bottom;
    final safeLeft = mediaPadding.left;
    final safeRight = mediaPadding.right;
    _lastDpr = MediaQuery.devicePixelRatioOf(context);

    return LayoutBuilder(
      builder: (context, outerConstraints) {
        final screenW = outerConstraints.maxWidth;
        final screenH = outerConstraints.maxHeight;

        // 横屏模式：自动切换为「左封面/MV + 右控制区」双栏分屏布局
        if (screenW > screenH * 1.1) {
          return _buildLandscapeLayout(
            context: context,
            resolvedSong: resolvedSong,
            isFavorited: isFavorited,
            isOnline: isOnline,
            screenW: screenW,
            screenH: screenH,
            safeTop: safeTop,
            safeBottom: safeBottom,
            safeLeft: safeLeft,
            safeRight: safeRight,
          );
        }

        // 1. 封面几何计算（保持与原版 YT Music 完全一致的黄金位置与尺寸）
        const double topBarH = 52.0;
        const double coverSideMargin = 24.0;
        const double handleCollapsedH = 52.0;
        const double fixedBelowCoverH = 268.0;
        final double availForCoverAndVSpace = math.max(
          200.0,
          screenH -
              safeTop -
              safeBottom -
              topBarH -
              handleCollapsedH -
              fixedBelowCoverH,
        );
        final double normalCoverSide = math.min(
          math.max(0.0, screenW - coverSideMargin * 2),
          math.max(160.0, availForCoverAndVSpace - 52.0),
        );
        final double extraVertical = math.max(
          24.0,
          availForCoverAndVSpace - normalCoverSide,
        );
        // 封面位置稍微往下一点点，与原版 YT Music 视觉重心完全对齐
        final double coverTopGap = (extraVertical * 0.58).clamp(28.0, 44.0);
        final double normalCoverLeft = (screenW - normalCoverSide) / 2.0;
        final double normalCoverTop = safeTop + topBarH + coverTopGap;

        if (normalCoverSide > 0) {
          _lastMeasuredCoverSide = normalCoverSide;
          widget.onCoverRectMeasured?.call(
            Rect.fromLTWH(
              normalCoverLeft,
              normalCoverTop,
              normalCoverSide,
              normalCoverSide,
            ),
          );
        }

        // 2. 下半区四件套位置：1:1 对齐原版 YT Music，
        // 歌名和歌手稍微往上一丢丢，配合稍大一点的胶囊按钮与五键控制栏
        final double queueHandleTop = screenH - safeBottom - handleCollapsedH;
        final double normalTransportTop = queueHandleTop - 28.0 - 78.0;
        final double normalSeekTop = normalTransportTop - 54.0;
        final double normalCapsuleTop = normalSeekTop - 60.0;
        final double normalTitleTop = math.max(
          normalCoverTop + normalCoverSide + 10.0,
          normalCapsuleTop - 78.0,
        );

        return Stack(
          fit: StackFit.expand,
          children: [
            // 封面 / 全宽无界 MV 视频层
            Positioned(
              left: _isVideoMode ? 0.0 : normalCoverLeft,
              top: normalCoverTop,
              width: _isVideoMode ? screenW : normalCoverSide,
              height: normalCoverSide,
              child: _isVideoMode
                  ? _buildInlineMvPlayer(context, resolvedSong, 0.0)
                  : _buildCover(
                      context,
                      resolvedSong,
                      normalCoverSide,
                      borderRadius: 12.0,
                    ),
            ),

            // 顶部栏
            Positioned(
              left: 0,
              right: 0,
              top: safeTop,
              height: topBarH,
              child: _buildTopBar(context, resolvedSong),
            ),

            // 歌名与歌手名
            Positioned(
              left: 24,
              right: 24,
              top: normalTitleTop,
              child: _buildTitleAndArtist(context, resolvedSong),
            ),

            // 胶囊操作栏（外层铺满全屏宽度，内部 SingleChildScrollView 设 24px 内边距，消除右侧硬截断）
            Positioned(
              left: 0,
              right: 0,
              top: normalCapsuleTop,
              child: _buildCapsuleRow(
                context,
                resolvedSong,
                isFavorited,
                isOnline,
              ),
            ),

            // 播放进度条
            Positioned(
              left: 18,
              right: 18,
              top: normalSeekTop,
              child: _buildSeekBar(context, resolvedSong),
            ),

            // 五键播放控制栏（左右 24px 严格对齐进度条与歌名两端）
            Positioned(
              left: 24,
              right: 24,
              top: normalTransportTop,
              child: _buildTransportControls(context),
            ),

            // 底部「接下来播放」把手（点击或上滑触发全屏展开动画，1:1 复刻歌词展开动画）
            Positioned(
              left: 0,
              right: 0,
              top: queueHandleTop,
              height: handleCollapsedH + safeBottom,
              child: _buildBottomQueueHandle(context, resolvedSong, safeBottom),
            ),
          ],
        );
      },
    );
  }

  /// 横屏模式布局：左栏封面/MV（位置偏上对齐视觉重心）+ 右栏紧凑对齐控制区
  Widget _buildLandscapeLayout({
    required BuildContext context,
    required Song resolvedSong,
    required bool isFavorited,
    required bool isOnline,
    required double screenW,
    required double screenH,
    required double safeTop,
    required double safeBottom,
    required double safeLeft,
    required double safeRight,
  }) {
    final padLeft = math.max(16.0, safeLeft + 10.0);
    final padRight = math.max(20.0, safeRight + 14.0);
    final padTop = math.max(6.0, safeTop);
    final padBottom = math.max(8.0, safeBottom + 4.0);
    final availW = math.max(320.0, screenW - padLeft - padRight);
    final availH = math.max(180.0, screenH - padTop - padBottom);

    // 视频模式下给左栏留更宽比例以舒展 16:9 画面，音频封面模式保持均衡分栏
    final leftColW = availW * (_isVideoMode ? 0.48 : 0.44);
    const double topBarH = 44.0;
    final bodyH = math.max(120.0, availH - topBarH);
    final coverSide = math
        .min(leftColW - 20.0, bodyH - 12.0)
        .clamp(116.0, 320.0);

    // 封面与 MV 统一向上微调，抵消顶部切换栏占高，使视觉重心落在屏幕黄金中轴偏上处
    const double coverAlignY = -0.16;
    const double mvAlignY = -0.34;
    final coverLeft = padLeft + (leftColW - coverSide) / 2.0;
    final coverTop =
        padTop + topBarH + (bodyH - coverSide) * ((1.0 + coverAlignY) / 2.0);

    _lastMeasuredCoverSide = coverSide;
    widget.onCoverRectMeasured?.call(
      Rect.fromLTWH(coverLeft, coverTop, coverSide, coverSide),
    );

    final bool isCompactHeight = availH < 330.0;

    return Stack(
      fit: StackFit.expand,
      children: [
        Padding(
          padding: EdgeInsets.only(
            top: padTop,
            bottom: padBottom,
            left: padLeft,
            right: padRight,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 左栏：顶栏切换器 + 位置偏上的封面 / 16:9 MV 卡片
              SizedBox(
                width: leftColW,
                child: Column(
                  children: [
                    SizedBox(
                      height: topBarH,
                      child: _buildTopBar(context, resolvedSong),
                    ),
                    Expanded(
                      child: Align(
                        alignment: Alignment(
                          0.0,
                          _isVideoMode ? mvAlignY : coverAlignY,
                        ),
                        child: _isVideoMode
                            ? Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6.0,
                                ),
                                child: AspectRatio(
                                  aspectRatio: 16 / 9,
                                  child: _buildInlineMvPlayer(
                                    context,
                                    resolvedSong,
                                    14.0,
                                  ),
                                ),
                              )
                            : _buildCover(
                                context,
                                resolvedSong,
                                coverSide,
                                borderRadius: 12.0,
                              ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 20),
              // 右栏：左对齐歌名/歌手 + 胶囊操作栏 + 进度条 + 紧凑五键控制栏 + 底部胶囊队列入口
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(
                    top: isCompactHeight ? 4.0 : 12.0,
                    bottom: isCompactHeight ? 2.0 : 6.0,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Spacer(flex: 1),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: _buildTitleAndArtist(context, resolvedSong),
                      ),
                      const Spacer(flex: 2),
                      _buildCapsuleRow(
                        context,
                        resolvedSong,
                        isFavorited,
                        isOnline,
                        horizontalPadding: 8,
                      ),
                      const Spacer(flex: 2),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 2),
                        child: _buildSeekBar(context, resolvedSong),
                      ),
                      const Spacer(flex: 2),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: _buildTransportControls(
                          context,
                          compact: true,
                        ),
                      ),
                      const Spacer(flex: 3),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: _buildBottomQueueHandle(
                          context,
                          resolvedSong,
                          0,
                          landscapeCard: true,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 顶栏：折叠按钮、原版 YT「🎧 音频 / ▶️ 视频」胶囊切换器与更多选项
  Widget _buildTopBar(BuildContext context, Song resolvedSong) {
    final hasMv = _hasMv;

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onVerticalDragStart: widget.onDragStart,
      onVerticalDragUpdate: widget.onDragUpdate,
      onVerticalDragEnd: widget.onDragEnd,
      onVerticalDragCancel: widget.onDragCancel,
      child: SizedBox(
        height: 52,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Stack(
            alignment: Alignment.center,
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: IconButton(
                  icon: const Icon(
                    Icons.keyboard_arrow_down,
                    color: Colors.white,
                    size: 30,
                  ),
                  onPressed: () {
                    if (_queueCtrl.value > 0.1) {
                      _closeQueue();
                    } else {
                      widget.onCollapse();
                    }
                  },
                ),
              ),
              // 原版 YT Music 音频/视频切换胶囊（左：耳机，右：视频播放框，无 MV 时变灰）
              Container(
                height: 32,
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.10),
                    width: 0.5,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        if (_isVideoMode) {
                          _exitVideoMode(resumeAudio: true);
                        }
                      },
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        curve: Curves.easeOutCubic,
                        height: 28,
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        decoration: BoxDecoration(
                          color: !_isVideoMode
                              ? Colors.white.withValues(alpha: 0.22)
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Center(
                          child: Icon(
                            Icons.headphones_outlined,
                            size: 16,
                            color: !_isVideoMode
                                ? Colors.white
                                : Colors.white70,
                          ),
                        ),
                      ),
                    ),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: hasMv ? () => _enterVideoMode(resolvedSong) : null,
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        curve: Curves.easeOutCubic,
                        height: 28,
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        decoration: BoxDecoration(
                          color: _isVideoMode
                              ? Colors.white.withValues(alpha: 0.22)
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Center(
                          child: Icon(
                            Icons.smart_display_outlined,
                            size: 17,
                            color: !hasMv
                                ? Colors.white24
                                : (_isVideoMode
                                      ? Colors.white
                                      : Colors.white70),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: IconButton(
                  icon: const Icon(
                    Icons.more_vert,
                    color: Colors.white,
                    size: 24,
                  ),
                  onPressed: () => YtMoreMenu.show(
                    context,
                    resolvedSong,
                    onPushPage: widget.onPushPage,
                    onDismissAndPush: widget.onDismissAndPush,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 原地内嵌 MV 视频播放器（竖屏无界模式用上下 ShaderMask 羽化消除横线，横屏卡片模式保留完整圆角与轻边框）
  Widget _buildInlineMvPlayer(
    BuildContext context,
    Song resolvedSong,
    double borderRadius,
  ) {
    final ctrl = _videoController;
    final initialized = ctrl != null && ctrl.value.isInitialized;
    final aspect = initialized && ctrl.value.aspectRatio > 0
        ? ctrl.value.aspectRatio
        : 16 / 9;
    final bool isCardMode = borderRadius > 0.5;

    Widget content = ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _onTapMvArea,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (isCardMode) const ColoredBox(color: Color(0x66000000)),
            if (initialized)
              Center(
                child: isCardMode
                    ? AspectRatio(
                        aspectRatio: aspect,
                        child: VideoPlayer(ctrl),
                      )
                    : ShaderMask(
                        shaderCallback: (rect) => const LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: [0.0, 0.11, 0.89, 1.0],
                          colors: [
                            Colors.transparent,
                            Colors.black,
                            Colors.black,
                            Colors.transparent,
                          ],
                        ).createShader(rect),
                        blendMode: BlendMode.dstIn,
                        child: AspectRatio(
                          aspectRatio: aspect,
                          child: VideoPlayer(ctrl),
                        ),
                      ),
              ),
            if (_videoLoading)
              const Center(
                child: CircularProgressIndicator(
                  color: Colors.white70,
                  strokeWidth: 2.5,
                ),
              ),
            if (_videoError != null && !_videoLoading)
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.error_outline_rounded,
                      color: Colors.white54,
                      size: 36,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      _videoError!,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextButton(
                      onPressed: () {
                        _isVideoMode = false;
                        _enterVideoMode(resolvedSong);
                      },
                      child: const Text(
                        '重试',
                        style: TextStyle(color: Colors.white),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );

    if (!isCardMode) return content;

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(borderRadius),
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.12),
          width: 0.8,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.42),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: content,
    );
  }

  Widget _buildPagerPage(Song? neighborSong) {
    if (neighborSong == null) return const SizedBox.shrink();
    final resolved = YtMoreMenu.resolveMatchedSong(neighborSong);
    return PlayerArtworkImage(
      artworkUri: resolved.artworkUri,
      fallbackFilePath: resolved.localPath,
      isFill: true,
      fit: BoxFit.cover,
      iconSize: 48,
      backgroundColor: Colors.white12,
      iconColor: Colors.white54,
    );
  }

  Widget _buildCurrentCoverPage(Song resolvedSong, double borderRadius) {
    final artwork = DepthCoverHost(
      artworkUri: resolvedSong.artworkUri,
      fallbackFilePath: resolvedSong.localPath,
      fit: BoxFit.cover,
      iconSize: 48,
      backgroundColor: Colors.white12,
      iconColor: Colors.white54,
    );
    return CoverFlipCrossfade(
      version: resolvedSong.artworkUri,
      fallbackFilePath: resolvedSong.localPath,
      iconSize: 48,
      enabled: !_suppressCoverFlip,
      radius: borderRadius,
      direction: _coverFlipDirection,
      readinessProbe: (uri, width, dpr) => isPlayerArtworkReady(
        artworkUri: uri,
        settledLogicalWidth: width,
        devicePixelRatio: dpr,
      ),
      child: resolvedSong.isOnline && _dynamicCoverReady
          ? Stack(
              fit: StackFit.expand,
              children: [
                artwork,
                DynamicCoverView(song: resolvedSong, enabled: true),
              ],
            )
          : artwork,
    );
  }

  Widget _buildCover(
    BuildContext context,
    Song resolvedSong,
    double side, {
    double borderRadius = 12.0,
    bool queueExpanded = false,
  }) {
    final colorScheme = Theme.of(context).colorScheme;

    final coverContent = SizedBox(
      width: side,
      height: side,
      child: Selector<PlayerProvider, (Song?, Song?)>(
        selector: (_, p) =>
            (_pagerNeighborSong(p, -1), _pagerNeighborSong(p, 1)),
        builder: (context, neighbors, _) {
          final prevSong = neighbors.$1;
          final nextSong = neighbors.$2;
          return PlayerCoverSlot(
            songId: resolvedSong.id,
            artworkUri: resolvedSong.artworkUri,
            fallbackFilePath: resolvedSong.localPath,
            iconSize: 48,
            placeholderColor: Colors.white12,
            shadowColor: colorScheme.shadow,
            eligible: () =>
                !widget.dockMode &&
                !_isVideoMode &&
                widget.lyricsExpansion.value <= 0.001 &&
                _queueCtrl.value <= 0.001 &&
                _commentsAnim.value <= 0.001 &&
                _artistAnim.value <= 0.001 &&
                _songInfoAnim.value <= 0.001 &&
                _actionAnim.value <= 0.001,
            settledScale: 1.0,
            settledAnchor: Alignment.center,
            child: SongDanmakuHost(
              cover: PlayerCoverShadow.wrap(
                shadowColor: colorScheme.shadow,
                child: ValueListenableBuilder<bool>(
                  valueListenable: SettingsRepository.coverSwipeSwitchEnabled,
                  builder: (context, swipeOn, _) => CoverSwitchPager(
                    key: _coverPagerKey,
                    side: side,
                    radius: borderRadius,
                    swipeEnabled: swipeOn && !kTvBuild && !widget.dockMode,
                    pages: [
                      _buildPagerPage(prevSong),
                      _buildCurrentCoverPage(resolvedSong, borderRadius),
                      _buildPagerPage(nextSong),
                    ],
                    canGoPrevious: prevSong != null && !queueExpanded,
                    canGoNext: nextSong != null && !queueExpanded,
                    onCommit: _onCoverPagerCommit,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onVerticalDragStart: widget.onDragStart,
      onVerticalDragUpdate: widget.onDragUpdate,
      onVerticalDragEnd: widget.onDragEnd,
      onVerticalDragCancel: widget.onDragCancel,
      child: AnimatedBuilder(
        animation: Listenable.merge([
          widget.lyricsExpansion,
          _queueCtrl,
          _commentsAnim,
          _artistAnim,
          _songInfoAnim,
          _actionAnim,
        ]),
        child: coverContent,
        builder: (context, child) {
          final drawerActive =
              widget.lyricsExpansion.value > 0.001 ||
              _queueCtrl.value > 0.001 ||
              _commentsAnim.value > 0.001 ||
              _artistAnim.value > 0.001 ||
              _songInfoAnim.value > 0.001 ||
              _actionAnim.value > 0.001;
          return Opacity(
            opacity: drawerActive ? 0.0 : 1.0,
            child: IgnorePointer(ignoring: drawerActive, child: child),
          );
        },
      ),
    );
  }

  Widget _buildTitleAndArtist(BuildContext context, Song song) {
    final title = song.displayName;
    final artist = song.artist;
    const titleStyle = TextStyle(
      color: Colors.white,
      fontSize: 22,
      fontWeight: FontWeight.w800,
      letterSpacing: -0.3,
    );
    const subtitleStyle = TextStyle(
      color: Colors.white70,
      fontSize: 15,
      fontWeight: FontWeight.w400,
    );

    final titleBlock = Align(
      alignment: Alignment.centerLeft,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            onTap: () {
              if (widget.onOpenSongInfo != null) {
                widget.onOpenSongInfo!();
                return;
              }
              final push =
                  widget.onDismissAndPush ??
                  widget.onPushPage ??
                  Navigator.of(context).push;
              YtMoreMenu.navigateToAlbum(context, song, push);
            },
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child: GentleScrollingText(title, style: titleStyle)),
                const SizedBox(width: 4),
                const Icon(
                  Icons.chevron_right,
                  color: Colors.white70,
                  size: 22,
                ),
              ],
            ),
          ),
          const SizedBox(height: 2),
          GestureDetector(
            onTap: () {
              if (widget.onOpenArtist != null) {
                widget.onOpenArtist!();
                return;
              }
              final push =
                  widget.onDismissAndPush ??
                  widget.onPushPage ??
                  Navigator.of(context).push;
              YtMoreMenu.navigateToArtist(context, song, push);
            },
            child: Text(
              artist,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: subtitleStyle,
            ),
          ),
        ],
      ),
    );

    return PlayerTitleSlot(
      title: title,
      subtitle: artist,
      titleStyle: titleStyle,
      subtitleStyle: subtitleStyle,
      align: Alignment.centerLeft,
      eligible: () =>
          !widget.dockMode &&
          widget.lyricsExpansion.value <= 0.001 &&
          _queueCtrl.value <= 0.001 &&
          _commentsAnim.value <= 0.001 &&
          _artistAnim.value <= 0.001 &&
          _songInfoAnim.value <= 0.001 &&
          _actionAnim.value <= 0.001,
      child: TitleSwitchFade(
        version: song.id,
        align: Alignment.centerLeft,
        child: titleBlock,
      ),
    );
  }

  /// 弹出 MV 清晰度切换底部面板
  void _showMvQualitySheet(BuildContext context) {
    if (_mvQualities.isEmpty) {
      showToast('当前 MV 仅提供默认清晰度');
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white24,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  '选择视频清晰度',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                for (int i = 0; i < _mvQualities.length; i++)
                  ListTile(
                    leading: Icon(
                      i == _mvQualityIndex
                          ? Icons.radio_button_checked_rounded
                          : Icons.radio_button_off_rounded,
                      color: i == _mvQualityIndex
                          ? Colors.white
                          : Colors.white54,
                      size: 20,
                    ),
                    title: Text(
                      _mvQualities[i].quality,
                      style: TextStyle(
                        color: i == _mvQualityIndex
                            ? Colors.white
                            : Colors.white70,
                        fontWeight: i == _mvQualityIndex
                            ? FontWeight.w700
                            : FontWeight.w400,
                      ),
                    ),
                    onTap: () {
                      Navigator.of(ctx).pop();
                      _switchMvQuality(i);
                    },
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 胶囊栏：
  /// - 音频模式：`[ ♥ 喜欢 | ⭐ 收藏 ]`、(激活时自动跳到此处的 `[ ⏱ 倒计时 ]`)、`[ 歌词 ]`、`[ 保存 ]`、`[ 评论 ]`、`[ 曲谱 ]`、`[ 音效 ]`、(未开启时排在末尾的 `[ ⏱ 定时 ]`)
  /// - MV 视频模式：`[ ♥ 喜欢 | ⭐ 收藏 ]`、(激活时 `[ ⏱ 倒计时 ]`)、`[ 投屏 ]`、`[ 清晰度 ]`、`[ 全屏 ]`、`[ 保存 ]`、`[ 评论 ]`、(未开启时 `[ ⏱ 定时 ]`)
  Widget _buildCapsuleRow(
    BuildContext context,
    Song song,
    bool isFavorited,
    bool isOnline, {
    double horizontalPadding = 24.0,
  }) {
    final hasSheet = song.albumAudioId != null && song.albumAudioId!.isNotEmpty;
    final sleepActive = context.select<PlayerProvider, bool>(
      (p) => p.isSleepTimerActive,
    );
    final currentQualityLabel =
        (_mvQualities.isNotEmpty &&
            _mvQualityIndex >= 0 &&
            _mvQualityIndex < _mvQualities.length)
        ? '清晰度 · ${_mvQualities[_mvQualityIndex].quality}'
        : '清晰度';

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      physics: const BouncingScrollPhysics(),
      padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
      child: Row(
        children: [
          // 原版 YT 双联胶囊：[ ♥ 喜欢 | ⭐ 收藏(默认收藏歌单) ]
          // 云盘歌曲不支持官方曲库写入（Song.supportsLibraryWrite），隐藏该组
          if (song.supportsLibraryWrite)
            _buildLikeAndCollectSplitPill(
              context: context,
              song: song,
              isFavorited: isFavorited,
              isOnline: isOnline,
            ),
          // 定时开启后自动跳到「音乐收藏」的后面并实时显示倒计时
          if (sleepActive) ...[
            const SizedBox(width: 10),
            _buildSleepTimerCapsule(context, active: true),
          ],
          if (_isVideoMode) ...[
            const SizedBox(width: 10),
            _buildCapsuleButton(
              icon: Icons.cast_rounded,
              label: '投屏',
              onTap: () => showM3EModalBottomSheet(
                context: context,
                isScrollControlled: true,
                backgroundColor: Theme.of(context)
                    .colorScheme
                    .surfaceContainerLow,
                builder: (_) => DlnaCastSheet(
                  mvUrl: _currentVideoUrl,
                  mvTitle: '${song.displayName} - ${song.artist} (MV)',
                ),
              ),
            ),
            const SizedBox(width: 10),
            _buildCapsuleButton(
              icon: Icons.hd_outlined,
              label: currentQualityLabel,
              onTap: () => _showMvQualitySheet(context),
            ),
            const SizedBox(width: 10),
            _buildCapsuleButton(
              icon: Icons.fullscreen_rounded,
              label: '全屏',
              onTap: () {
                final url = _currentVideoUrl;
                _exitVideoMode(resumeAudio: false);
                final push = widget.onPushPage ?? Navigator.of(context).push;
                push(
                  MaterialPageRoute(
                    builder: (_) =>
                        MvPlayerPage(song: song, directVideoUrl: url),
                  ),
                );
              },
            ),
            if (song.supportsLibraryWrite) ...[
              const SizedBox(width: 10),
              _buildCapsuleButton(
                icon: Icons.playlist_add,
                label: '保存',
                onTap: () {
                  if (widget.onOpenSave != null) {
                    widget.onOpenSave!();
                  } else {
                    showAddToPlaylistDialog(context, song);
                  }
                },
              ),
            ],
            const SizedBox(width: 10),
            _buildCapsuleButton(
              icon: Icons.comment_outlined,
              label: '评论',
              onTap: () {
                if (widget.onOpenComments != null) {
                  widget.onOpenComments!();
                } else {
                  showSongCommentsSheet(context, song);
                }
              },
            ),
          ] else ...[
            const SizedBox(width: 10),
            _buildCapsuleButton(
              icon: Icons.subtitles_outlined,
              label: '歌词',
              onTap: widget.onOpenLyrics,
            ),
            if (song.supportsLibraryWrite) ...[
              const SizedBox(width: 10),
              _buildCapsuleButton(
                icon: Icons.playlist_add,
                label: '保存',
                onTap: () {
                  if (widget.onOpenSave != null) {
                    widget.onOpenSave!();
                  } else {
                    showAddToPlaylistDialog(context, song);
                  }
                },
              ),
            ],
            const SizedBox(width: 10),
            _buildCapsuleButton(
              icon: Icons.comment_outlined,
              label: '评论',
              onTap: () {
                if (widget.onOpenComments != null) {
                  widget.onOpenComments!();
                } else {
                  showSongCommentsSheet(context, song);
                }
              },
            ),
            if (hasSheet) ...[
              const SizedBox(width: 10),
              _buildCapsuleButton(
                icon: Icons.library_music_outlined,
                label: '曲谱',
                onTap: () {
                  if (widget.onOpenSheet != null) {
                    widget.onOpenSheet!();
                  } else {
                    showSongSheetSheet(context, song);
                  }
                },
              ),
            ],
            const SizedBox(width: 10),
            _buildCapsuleButton(
              icon: Icons.graphic_eq,
              label: '音效',
              onTap: () {
                if (widget.onOpenSound != null) {
                  widget.onOpenSound!();
                } else {
                  final push = widget.onPushPage ?? Navigator.of(context).push;
                  push(
                    MaterialPageRoute(
                      builder: (_) => const SoundsPage(),
                    ),
                  );
                }
              },
            ),
          ],
          // 未开启定时时排在胶囊行最后面
          if (!sleepActive) ...[
            const SizedBox(width: 10),
            _buildSleepTimerCapsule(context, active: false),
          ],
        ],
      ),
    );
  }

  Widget _buildSleepTimerCapsule(BuildContext context, {required bool active}) {
    final playerProvider = context.read<PlayerProvider>();
    if (!active) {
      return _buildCapsuleButton(
        icon: Icons.timer_outlined,
        label: '定时',
        onTap: () => showSleepTimerSheet(
          context: context,
          player: playerProvider,
        ),
      );
    }

    return ValueListenableBuilder<Duration?>(
      valueListenable: playerProvider.sleepTimerRemainingNotifier,
      builder: (context, remaining, _) {
        final mode = playerProvider.sleepTimerMode;
        String label;
        if (mode == SleepTimerMode.endOfTrack) {
          label = '播完本曲';
        } else if (remaining != null) {
          label = formatSleepTimerRemaining(remaining);
        } else {
          label = '定时中';
        }

        return InkWell(
          onTap: () => showSleepTimerSheet(
            context: context,
            player: playerProvider,
          ),
          borderRadius: BorderRadius.circular(22),
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: 14.5,
              vertical: 8.5,
            ),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.22),
              borderRadius: BorderRadius.circular(22),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.38),
                width: 0.8,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.timer_rounded,
                  size: 19,
                  color: Colors.white,
                ),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 合体双联胶囊：`[ ♥ 喜欢 | ⭐ 收藏 ]`（纯白高亮 + 极简白光微粒扩散动效，无震动）
  Widget _buildLikeAndCollectSplitPill({
    required BuildContext context,
    required Song song,
    required bool isFavorited,
    required bool isOnline,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(22),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            onTap: () {
              if (!isFavorited) {
                setState(() => _likeBurstTrigger++);
              }
              if (isOnline) {
                context.read<FavoritesProvider>().toggleFavorite(song);
              } else {
                context.read<LocalFavoritesProvider>().toggleFavorite(song.id);
              }
            },
            onLongPress: isOnline
                ? () => showAiRecommendSheet(context, song)
                : null,
            borderRadius: const BorderRadius.horizontal(
              left: Radius.circular(22),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(15.5, 8.5, 12.5, 8.5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _YtMinimalBurstIcon(
                    songKey: song.id,
                    active: isFavorited,
                    burstTrigger: _likeBurstTrigger,
                    activeIcon: Icons.favorite_rounded,
                    inactiveIcon: Icons.favorite_border_rounded,
                    size: 19.5,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '喜欢',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 13.5,
                      fontWeight: isFavorited
                          ? FontWeight.w700
                          : FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          ),
          Container(
            width: 1,
            height: 17,
            color: Colors.white.withValues(alpha: 0.22),
          ),
          InkWell(
            onTap: () => _toggleDefaultCollection(song),
            borderRadius: const BorderRadius.horizontal(
              right: Radius.circular(22),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12.5, 8.5, 15.5, 8.5),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _YtMinimalBurstIcon(
                    songKey: song.id,
                    active: _defaultStarred,
                    burstTrigger: _collectBurstTrigger,
                    activeIcon: Icons.star_rounded,
                    inactiveIcon: Icons.star_border_rounded,
                    size: 20.5,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    '收藏',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 13.5,
                      fontWeight: _defaultStarred
                          ? FontWeight.w700
                          : FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCapsuleButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    Color iconColor = Colors.white,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(22),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 15.5, vertical: 8.5),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(22),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 19.5, color: iconColor),
            const SizedBox(width: 6),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSeekBar(BuildContext context, Song song) {
    final vCtrl = _videoController;
    if (_isVideoMode && vCtrl != null && vCtrl.value.isInitialized) {
      return ValueListenableBuilder<VideoPlayerValue>(
        valueListenable: vCtrl,
        builder: (context, vVal, _) {
          return PlayerSeekBar(
            position: vVal.position,
            duration: vVal.duration,
            isPlaying: vVal.isPlaying,
            speed: vVal.playbackSpeed,
            md3Style: true,
            waveEnabled: false,
            activeColor: Colors.white,
            inactiveColor: Colors.white24,
            labelColor: Colors.white70,
            onSeekStart: () {
              _isSeekingVideo = true;
              _wasPlayingBeforeDrag = vCtrl.value.isPlaying;
              if (_wasPlayingBeforeDrag) {
                vCtrl.pause();
              }
            },
            onSeekEnd: (pos) async {
              AppHaptics.tick(HapticCategory.transport);
              try {
                await vCtrl.seekTo(pos);
                if (_wasPlayingBeforeDrag) {
                  await vCtrl.play();
                }
              } finally {
                _isSeekingVideo = false;
              }
            },
          );
        },
      );
    }

    return Selector<
      PlayerProvider,
      ({Duration duration, bool isPlaying, bool isBuffering, double speed})
    >(
      selector: (_, p) => (
        duration: p.duration ?? Duration.zero,
        isPlaying: p.isPlaying,
        isBuffering:
            p.isStreamBuffering ||
            p.isWaitingForAudioStart ||
            p.isAwaitingPlaybackProgress,
        speed: p.speed,
      ),
      builder: (context, state, _) {
        final playerProvider = context.read<PlayerProvider>();
        if (state.isBuffering) {
          if (!_bufferingPulseController.isAnimating) {
            _bufferingPulseController.repeat(reverse: true);
          }
        } else {
          if (_bufferingPulseController.isAnimating) {
            _bufferingPulseController.stop();
            _bufferingPulseController.value = 1.0;
          }
        }

        return ValueListenableBuilder<bool>(
          valueListenable: kSeekBarWaveEnabled,
          builder: (context, waveEnabled, _) {
            return ListenableBuilder(
              listenable: Listenable.merge([
                playerProvider.positionNotifier,
                playerProvider.crossfadeActiveNotifier,
                playerProvider.automixHintNotifier,
                playerProvider.accompanyActiveNotifier,
                playerProvider.accompanyLoadingNotifier,
              ]),
              builder: (context, _) {
                final position = playerProvider.positionNotifier.value;
                return AnimatedBuilder(
                  animation: _bufferingPulseController,
                  builder: (context, _) {
                    final pulse = state.isBuffering
                        ? Curves.easeInOutSine.transform(
                            _bufferingPulseController.value,
                          )
                        : 1.0;
                    final activeColor = state.isBuffering
                        ? Color.lerp(
                            Colors.white.withValues(alpha: 0.38),
                            Colors.white,
                            pulse,
                          )!
                        : Colors.white;
                    final inactiveColor = state.isBuffering
                        ? Color.lerp(
                            Colors.white.withValues(alpha: 0.14),
                            Colors.white.withValues(alpha: 0.46),
                            pulse,
                          )!
                        : Colors.white24;

                    return PlayerSeekBar(
                      position: position,
                      duration: state.duration,
                      isPlaying: state.isPlaying && !state.isBuffering,
                      speed: state.speed,
                      md3Style: true,
                      waveEnabled: waveEnabled,
                      activeColor: activeColor,
                      inactiveColor: inactiveColor,
                      labelColor: Colors.white70,
                      labelRowHints: playerHintPillsFor(
                        playerProvider,
                        amStyle: true,
                      ),
                      climaxStart: song.climaxStart?.toDouble(),
                      climaxEnd: song.climaxEnd?.toDouble(),
                      onSeekStart: () {
                        final wasPlaying =
                            playerProvider.isPlaying || AudioService().playing;
                        _wasPlayingBeforeDrag = wasPlaying;
                        _activeSeekSession = playerProvider.beginSeekSession(
                          wasPlaying: wasPlaying,
                        );
                      },
                      onSeekEnd: (pos) async {
                        AppHaptics.tick(HapticCategory.transport);
                        final session = _activeSeekSession;
                        _activeSeekSession = null;
                        if (session != null) {
                          await playerProvider.completeSeekSession(
                            session,
                            pos,
                            forceNotify: true,
                          );
                        } else {
                          await playerProvider.seek(pos, forceNotify: true);
                          if (_wasPlayingBeforeDrag) {
                            await playerProvider.resume();
                          }
                        }
                      },
                    );
                  },
                );
              },
            );
          },
        );
      },
    );
  }

  Widget _buildTransportControls(BuildContext context, {bool compact = false}) {
    final double circleSize = compact ? 62 : 78;
    final double playIconSize = compact ? 32 : 38;
    final double skipIconSize = compact ? 38 : 44;
    final double skipBoxSize = compact ? 44 : 48;
    final double modeIconSize = compact ? 26 : 30;
    final double modeBoxSize = compact ? 38 : 42;

    return Selector<
      PlayerProvider,
      ({
        bool isPlaying,
        bool isBuffering,
        bool shuffleEnabled,
        AppLoopMode loopMode,
        bool heartbeatEnabled,
      })
    >(
      selector: (_, p) => (
        isPlaying: p.isPlaying,
        isBuffering:
            p.isStreamBuffering ||
            p.isWaitingForAudioStart ||
            p.isAwaitingPlaybackProgress,
        shuffleEnabled: p.shuffleEnabled,
        loopMode: p.loopMode,
        heartbeatEnabled: p.heartbeatEnabled,
      ),
      builder: (context, state, _) {
        final playerProvider = context.read<PlayerProvider>();
        final audioService = AudioService();
        final loopMode = state.loopMode;
        final vCtrl = _videoController;

        final IconData loopIcon = switch (loopMode) {
          AppLoopMode.one => Icons.repeat_one_rounded,
          AppLoopMode.all || AppLoopMode.off => Icons.repeat_rounded,
        };

        Widget playPauseCircle(bool isPlayingNow) {
          return Container(
            width: circleSize,
            height: circleSize,
            decoration: const BoxDecoration(
              color: Colors.white,
              shape: BoxShape.circle,
            ),
            alignment: Alignment.center,
            child: PlayPauseMorphIcon(
              isPlaying: isPlayingNow,
              size: playIconSize,
              color: Colors.black,
            ),
          );
        }

        return Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            IconButton(
              padding: EdgeInsets.zero,
              constraints: BoxConstraints(
                minWidth: modeBoxSize,
                minHeight: modeBoxSize,
              ),
              tooltip: state.heartbeatEnabled
                  ? '心动模式：已开启'
                  : (state.shuffleEnabled ? '随机播放：已开启' : '随机播放：已关闭'),
              icon: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    state.heartbeatEnabled
                        ? Icons.favorite_rounded
                        : Icons.shuffle_rounded,
                    size: modeIconSize,
                    color: (state.heartbeatEnabled || state.shuffleEnabled)
                        ? Colors.white
                        : Colors.white60,
                  ),
                  const SizedBox(height: 2),
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 180),
                    width: 4,
                    height: 4,
                    decoration: BoxDecoration(
                      color: (state.heartbeatEnabled || state.shuffleEnabled)
                          ? Colors.white
                          : Colors.transparent,
                      shape: BoxShape.circle,
                    ),
                  ),
                ],
              ),
              onPressed: () async {
                AppHaptics.lightImpact(HapticCategory.transport);
                if (state.heartbeatEnabled) {
                  await playerProvider.setHeartbeat(false);
                  _lastPagerIndex = playerProvider.currentIndex;
                  return;
                }
                if (state.shuffleEnabled) {
                  await playerProvider.toggleShuffle();
                  await playerProvider.setLoopMode(AppLoopMode.off);
                  await playerProvider.setHeartbeat(true);
                  _lastPagerIndex = playerProvider.currentIndex;
                  return;
                }
                await playerProvider.toggleShuffle();
                _lastPagerIndex = playerProvider.currentIndex;
                // 开启随机播放时若处于单曲循环或不循环，自动联动切为列表循环，避免随机播放失效
                if (playerProvider.loopMode != AppLoopMode.all) {
                  await playerProvider.setLoopMode(AppLoopMode.all);
                  if (_isVideoMode &&
                      vCtrl != null &&
                      vCtrl.value.isInitialized) {
                    unawaited(vCtrl.setLooping(false));
                  }
                }
              },
            ),
            IconButton(
              padding: EdgeInsets.zero,
              constraints: BoxConstraints(
                minWidth: skipBoxSize,
                minHeight: skipBoxSize,
              ),
              icon: Icon(
                Icons.skip_previous_rounded,
                size: skipIconSize,
                color: Colors.white,
              ),
              onPressed: () {
                AppHaptics.click(HapticCategory.transport);
                if (_isVideoMode) {
                  _autoReenterVideoOnNextSong = true;
                }
                playerProvider.previous();
              },
            ),
            StreamBuilder<bool>(
              stream: audioService.playingStream,
              initialData: audioService.playing,
              builder: (context, snapshot) {
                final enginePlaying = snapshot.data ?? false;
                final effectivePlaying = state.isPlaying || enginePlaying;
                final showPauseIcon = effectivePlaying && !state.isBuffering;

                return GestureDetector(
                  onTap: () {
                    AppHaptics.click(HapticCategory.transport);
                    if (_isVideoMode &&
                        vCtrl != null &&
                        vCtrl.value.isInitialized) {
                      if (vCtrl.value.isPlaying) {
                        vCtrl.pause();
                      } else {
                        if (vCtrl.value.position >=
                            vCtrl.value.duration -
                                const Duration(milliseconds: 300)) {
                          vCtrl.seekTo(Duration.zero);
                        }
                        vCtrl.play();
                      }
                      return;
                    }
                    if (playerProvider.isPlaying || audioService.playing) {
                      playerProvider.pause();
                    } else {
                      playerProvider.resume();
                    }
                  },
                  child:
                      (_isVideoMode &&
                          vCtrl != null &&
                          vCtrl.value.isInitialized)
                      ? ValueListenableBuilder<VideoPlayerValue>(
                          valueListenable: vCtrl,
                          builder: (context, vVal, _) =>
                              playPauseCircle(vVal.isPlaying),
                        )
                      : playPauseCircle(showPauseIcon),
                );
              },
            ),
            IconButton(
              padding: EdgeInsets.zero,
              constraints: BoxConstraints(
                minWidth: skipBoxSize,
                minHeight: skipBoxSize,
              ),
              icon: Icon(
                Icons.skip_next_rounded,
                size: skipIconSize,
                color: Colors.white,
              ),
              onPressed: () {
                AppHaptics.click(HapticCategory.transport);
                if (_isVideoMode) {
                  _autoReenterVideoOnNextSong = true;
                }
                playerProvider.next();
              },
            ),
            IconButton(
              padding: EdgeInsets.zero,
              constraints: BoxConstraints(
                minWidth: modeBoxSize,
                minHeight: modeBoxSize,
              ),
              tooltip: switch (loopMode) {
                AppLoopMode.off => '循环关闭',
                AppLoopMode.all => '列表循环',
                AppLoopMode.one => '单曲循环',
              },
              icon: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    loopIcon,
                    size: modeIconSize,
                    color: loopMode != AppLoopMode.off
                        ? Colors.white
                        : Colors.white60,
                  ),
                  const SizedBox(height: 2),
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 180),
                    width: 4,
                    height: 4,
                    decoration: BoxDecoration(
                      color: loopMode != AppLoopMode.off
                          ? Colors.white
                          : Colors.transparent,
                      shape: BoxShape.circle,
                    ),
                  ),
                ],
              ),
              onPressed: () async {
                AppHaptics.lightImpact(HapticCategory.transport);
                if (playerProvider.heartbeatEnabled) {
                  await playerProvider.setHeartbeat(false);
                }
                await playerProvider.toggleLoopMode();
                if (_isVideoMode &&
                    vCtrl != null &&
                    vCtrl.value.isInitialized) {
                  unawaited(
                    vCtrl.setLooping(
                      playerProvider.loopMode == AppLoopMode.one,
                    ),
                  );
                }
              },
            ),
          ],
        );
      },
    );
  }

  /// 底部「接下来播放」入口把手（点击或向上拖拽直接以 1:1 歌词展开动画打开全屏播放列表抽屉）
  Widget _buildBottomQueueHandle(
    BuildContext context,
    Song currentSong,
    double safeBottom, {
    bool landscapeCard = false,
  }) {
    return Selector<PlayerProvider, String>(
      selector: (_, p) => (_pagerNeighborSong(p, 1) ?? currentSong).displayName,
      builder: (context, nextTitle, _) {
        if (landscapeCard) {
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _openQueue,
            onVerticalDragUpdate: _onQueueDragUpdate,
            onVerticalDragEnd: _onQueueDragEnd,
            child: Container(
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.10),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.08),
                  width: 0.6,
                ),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.queue_music_rounded,
                    size: 18,
                    color: Colors.white70,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '接下来播放 · $nextTitle',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  const Icon(
                    Icons.keyboard_arrow_up_rounded,
                    size: 20,
                    color: Colors.white54,
                  ),
                ],
              ),
            ),
          );
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _openQueue,
          onVerticalDragUpdate: _onQueueDragUpdate,
          onVerticalDragEnd: _onQueueDragEnd,
          child: Padding(
            padding: EdgeInsets.only(left: 20, right: 20, bottom: safeBottom),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(height: 8),
                Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white30,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 24,
                  child: Center(
                    child: Text(
                      '接下来播放 · $nextTitle',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 极简纯白微粒 + 细光环扩散回弹图标组件（用于 YT Music 播放页「喜欢 / 收藏」激活态，克制干净不俗气）
class _YtMinimalBurstIcon extends StatefulWidget {
  final String songKey;
  final bool active;
  final int burstTrigger;
  final IconData activeIcon;
  final IconData inactiveIcon;
  final double size;

  const _YtMinimalBurstIcon({
    required this.songKey,
    required this.active,
    required this.burstTrigger,
    required this.activeIcon,
    required this.inactiveIcon,
    required this.size,
  });

  @override
  State<_YtMinimalBurstIcon> createState() => _YtMinimalBurstIconState();
}

class _YtMinimalBurstIconState extends State<_YtMinimalBurstIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 440),
    );
  }

  @override
  void didUpdateWidget(covariant _YtMinimalBurstIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 仅在用户主动点击按钮使 burstTrigger 递增时才触发白光微粒动效，
    // 从主页进入播放页、后台完成默认收藏同步或切歌时绝不误触
    if (oldWidget.songKey != widget.songKey) {
      _controller.stop();
      _controller.value = 0.0;
    } else if (widget.burstTrigger > oldWidget.burstTrigger && widget.active) {
      _controller.forward(from: 0.0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  double _computeScale(double t) {
    if (t <= 0.0 || t >= 1.0) return 1.0;
    if (t < 0.22) {
      // 轻收蓄力 1.0 -> 0.78
      return 1.0 - (t / 0.22) * 0.22;
    }
    if (t < 0.58) {
      // 清脆弹起 0.78 -> 1.24
      final p = Curves.easeOutCubic.transform((t - 0.22) / 0.36);
      return 0.78 + p * 0.46;
    }
    // 柔和回落 1.24 -> 1.0
    final p = Curves.easeInOutCubic.transform((t - 0.58) / 0.42);
    return 1.24 - p * 0.24;
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, child) {
          final t = _controller.value;
          final scale = _computeScale(t);
          return CustomPaint(
            painter: t > 0.0 && t < 1.0
                ? _YtMinimalParticlePainter(progress: t)
                : null,
            child: Transform.scale(
              scale: scale,
              child: child,
            ),
          );
        },
        child: Icon(
          widget.active ? widget.activeIcon : widget.inactiveIcon,
          size: widget.size,
          color: Colors.white,
        ),
      ),
    );
  }
}

class _YtMinimalParticlePainter extends CustomPainter {
  final double progress;

  const _YtMinimalParticlePainter({required this.progress});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final ringCurve = Curves.easeOutCubic.transform(progress);
    final fadeOut = (1.0 - progress).clamp(0.0, 1.0);

    // 1. 极细纯白光环扩散
    final ringAlpha = (fadeOut * 0.62).clamp(0.0, 1.0);
    if (ringAlpha > 0.01) {
      final ringPaint = Paint()
        ..color = Colors.white.withValues(alpha: ringAlpha)
        ..style = PaintingStyle.stroke
        ..strokeWidth = (1.4 * (1.0 - ringCurve * 0.65)).clamp(0.4, 1.4);
      final ringRadius = size.width * (0.34 + ringCurve * 0.58);
      canvas.drawCircle(center, ringRadius, ringPaint);
    }

    // 2. 7 颗错落微粒沿径向轻盈散开并消隐
    const int count = 7;
    final dotPaint = Paint()..style = PaintingStyle.fill;
    for (int i = 0; i < count; i++) {
      final baseAngle = (i * 2 * math.pi / count) - math.pi / 2;
      final isMajor = i.isEven;
      final startDist = size.width * 0.36;
      final endDist = size.width * (isMajor ? 0.96 : 0.78);
      final dist = startDist + (endDist - startDist) * ringCurve;
      final dotRadius =
          (isMajor ? 1.65 : 1.2) * (1.0 - progress * 0.72).clamp(0.15, 1.0);
      final alpha = (fadeOut * (isMajor ? 0.88 : 0.65)).clamp(0.0, 1.0);
      if (alpha <= 0.01) continue;
      dotPaint.color = Colors.white.withValues(alpha: alpha);
      final offset = Offset(
        center.dx + math.cos(baseAngle) * dist,
        center.dy + math.sin(baseAngle) * dist,
      );
      canvas.drawCircle(offset, dotRadius, dotPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _YtMinimalParticlePainter oldDelegate) {
    return oldDelegate.progress != progress;
  }
}

