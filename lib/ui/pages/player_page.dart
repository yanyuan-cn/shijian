import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fast_gbk/fast_gbk.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../core/model.dart';
import '../../data/app_state.dart';
import '../../data/cloud_index.dart';
import '../../data/quark.dart';
import '../../data/settings.dart';
import '../../net/subtitle_online.dart';
import '../kit.dart';
import '../theme.dart';
import 'web_player_page.dart';

/// 全功能网盘视频播放器：
/// 多清晰度、字幕（内嵌/外挂/在线）、音轨、选集、连播、续播、倍速、
/// 手势（双击 ±10s、横滑拖动、左侧亮度、右侧音量）、画面比例、画中画、统计信息。
class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required this.item,
    this.entry,
    this.directUrl,
  });

  final Item item;

  /// 指定要播的某个网盘文件；为空则按已看集数自动取下一集。
  final CloudEntry? entry;

  /// 引擎兜底的直链（没有网盘索引条目时用）。
  final String? directUrl;

  static Future<void> open(BuildContext ctx, Item item,
      {CloudEntry? entry, String? directUrl}) async {
    await Navigator.of(ctx).push(MaterialPageRoute(
      builder: (_) => PlayerPage(
        item: item,
        entry: entry,
        directUrl: directUrl,
      ),
    ));
  }

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

const _native = MethodChannel('shijian/native');

class _PlayerPageState extends State<PlayerPage> {
  late final Player _player = Player(
    configuration: const PlayerConfiguration(
      title: '拾间',
      bufferSize: 32 * 1024 * 1024,
    ),
  );
  late final VideoController _controller = VideoController(_player);
  final _subs = <StreamSubscription>[];

  CloudEntry? _cur;
  List<CloudEntry> _episodes = const [];
  QuarkStream? _stream;
  QuarkVariant? _variant;
  String? _directUrl;

  bool _loading = true;
  bool _playing = false;
  bool _buffering = false;
  bool _showUi = true;
  bool _locked = false;
  bool _retrying = false;
  int _retried = 0;
  String? _error;
  String? _detail;

  Duration _pos = Duration.zero;
  Duration _dur = Duration.zero;
  double _vol = 100;
  double _speed = 1.0;
  BoxFit _fit = BoxFit.contain;
  double? _seekValue;
  String? _subtitleLabel;
  bool _showStats = false;

  Track _track = const Track();
  Tracks _tracks = const Tracks();

  bool _seeked = false;
  Timer? _saveTimer;
  Timer? _uiTimer;

  // 手势
  double _bright = -1;
  double _brightBase = 0.5;
  double _volBase = 100;
  Duration _dragStartPos = Duration.zero;
  double _dragDx = 0;
  double _dragDy = 0;
  bool _dragLeft = true;
  String _gestureLabel = '';
  bool _gestureVisible = false;

  int? _year() => widget.item.year == null ? null : int.tryParse(widget.item.year!);
  int? _season() {
    final s = widget.item.metaInt('season');
    return s == 0 ? null : s;
  }

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    _speed = Settings.getDouble('playerRate') ?? 1.0;
    _bind();
    _saveTimer = Timer.periodic(const Duration(seconds: 15), (_) => _save());
    _start();
  }

  void _bind() {
    _subs.add(_player.stream.position.listen((p) {
      _pos = p;
      if (mounted && _showUi) setState(() {});
      if (mounted && !_showUi) setState(() {});
    }));
    _subs.add(_player.stream.duration.listen((d) {
      _dur = d;
      if (mounted) setState(() {});
      _maybeResume(d);
    }));
    _subs.add(_player.stream.playing.listen((v) {
      if (mounted) setState(() => _playing = v);
    }));
    _subs.add(_player.stream.buffering.listen((b) {
      if (mounted) setState(() => _buffering = b);
    }));
    _subs.add(_player.stream.track.listen((t) {
      if (mounted) setState(() => _track = t);
    }));
    _subs.add(_player.stream.tracks.listen((t) {
      if (mounted) setState(() => _tracks = t);
    }));
    _subs.add(_player.stream.volume.listen((v) => _vol = v));
    _subs.add(_player.stream.rate.listen((r) => _speed = r));
    _subs.add(_player.stream.completed.listen((c) {
      if (c) _onCompleted();
    }));
    _subs.add(_player.stream.error.listen(_onError));
  }

  void _maybeResume(Duration d) {
    if (_seeked || d.inSeconds <= 5) return;
    _seeked = true;
    final resume = Settings.getBool('playerResume') ?? true;
    final start = resume ? widget.item.metaInt('pos') : 0;
    final skip = Settings.getInt('playerSkipIntro') ?? 0;
    if (start > 5 && start < d.inSeconds - 10) {
      _player.seek(Duration(seconds: start));
      if (mounted) toast(context, '已续播到 ${_fmt(Duration(seconds: start))}');
    } else if (skip > 0 && skip < d.inSeconds - 10) {
      _player.seek(Duration(seconds: skip));
    }
  }

  Future<void> _start() async {
    setState(() {
      _loading = true;
      _error = null;
      _detail = null;
    });
    try {
      final item = widget.item;
      CloudEntry? entry = widget.entry;
      if (entry == null && widget.directUrl == null) {
        entry = CloudIndex.nextEpisode(
          item.title,
          _season(),
          item.seenEps,
          year: _year(),
        );
      }
      if (entry != null) {
        _cur = entry;
        _episodes = _episodesFor(item, entry);
        await _openFid(entry.fid);
      } else if (widget.directUrl != null) {
        _directUrl = widget.directUrl;
        await _openDirect(widget.directUrl!);
      } else {
        setState(() {
          _loading = false;
          _error = '网盘里没找到这个的资源，先去「网盘」里扫一次目录。';
        });
      }
    } catch (e) {
      setState(() {
        _loading = false;
        _error = '$e';
        _detail = e is QuarkError ? e.detail : null;
      });
    }
  }

  List<CloudEntry> _episodesFor(Item item, CloudEntry cur) {
    var list = CloudIndex.matchFor(item.title, year: _year(), season: _season());
    if (list.isEmpty) return [cur];
    list = [...list]..sort((a, b) {
        final ea = a.episode ?? 0;
        final eb = b.episode ?? 0;
        if (ea != eb) return ea.compareTo(eb);
        return a.name.compareTo(b.name);
      });
    if (list.length == 1 && list.first.fid != cur.fid) return [cur];
    return list;
  }

  Future<void> _openFid(String fid) async {
    final prefer = Settings.getString('playerQuality') ?? 'auto';
    final stream = await QuarkApi.playStream(fid, prefer: prefer);
    _stream = stream;
    final keep = _variant?.resolution;
    QuarkVariant v = stream.picked;
    if (keep != null) {
      for (final x in stream.variants) {
        if (x.resolution == keep) {
          v = x;
          break;
        }
      }
    }
    await _playVariant(v);
  }

  Future<void> _playVariant(QuarkVariant v, {bool keepPosition = false}) async {
    _variant = v;
    final headers = QuarkApi.headersFor(
      userAgent: v.userAgent,
      referer: v.referer,
    );
    await _player.open(Media(v.url, httpHeaders: headers));
    await _player.setRate(_speed);
    await _player.setVolume(_vol);
    _seeked = keepPosition;
    if (mounted) {
      setState(() {
        _loading = false;
        _error = null;
        _detail = null;
      });
    }
    if (keepPosition) {
      final at = _pos;
      if (at.inMilliseconds > 500) await _player.seek(at);
    }
  }

  Future<void> _openDirect(String url) async {
    _directUrl = url;
    await _player.open(Media(url, httpHeaders: QuarkApi.playHeaders));
    await _player.setRate(_speed);
    await _player.setVolume(_vol);
    if (mounted) {
      setState(() {
        _loading = false;
        _error = null;
      });
    }
  }

  Future<void> _openEpisode(CloudEntry e) async {
    if (_cur?.fid == e.fid) return;
    await _save();
    _cur = e;
    _pos = Duration.zero;
    _dur = Duration.zero;
    _seeked = false;
    _retried = 0;
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
        _detail = null;
      });
    }
    try {
      await _openFid(e.fid);
    } catch (err) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '$err';
          _detail = err is QuarkError ? err.detail : null;
        });
      }
    }
  }

  CloudEntry? _nextEntry() {
    final cur = _cur;
    if (cur == null) return null;
    for (var i = 0; i < _episodes.length - 1; i++) {
      if (_episodes[i].fid == cur.fid) return _episodes[i + 1];
    }
    return null;
  }

  void _onCompleted() {
    _save();
    if (!mounted) return;
    if (!(Settings.getBool('playerAutoNext') ?? true)) return;
    if (widget.item.type != ST.tv) return;
    final next = _nextEntry();
    if (next != null) {
      toast(context, '自动播放下一集');
      _openEpisode(next);
    }
  }

  void _onError(String msg) {
    if (_retrying) return;
    if (_cur == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = msg;
        });
      }
      return;
    }
    if (_retried >= 3) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = msg;
        });
      }
      return;
    }
    _retrying = true;
    _retried++;
    final at = _pos;
    final cur = _cur!;
    final oldRes = _variant?.resolution;
    Future<void>.delayed(const Duration(milliseconds: 800), () async {
      try {
        if (!mounted) return;
        final stream = await QuarkApi.playStream(
          cur.fid,
          prefer: Settings.getString('playerQuality') ?? 'auto',
          force: true,
        );
        if (!mounted) return;
        _stream = stream;
        QuarkVariant v = stream.picked;
        if (oldRes != null) {
          for (final x in stream.variants) {
            if (x.resolution == oldRes) {
              v = x;
              break;
            }
          }
        }
        await _player.open(Media(v.url,
            httpHeaders: QuarkApi.headersFor(
                userAgent: v.userAgent, referer: v.referer)));
        if (at.inMilliseconds > 0) await _player.seek(at);
        _variant = v;
        _seeked = true;
        if (mounted) {
          toast(context, '直链过期，已自动重新取地址');
          setState(() {});
        }
      } catch (e) {
        if (mounted) {
          setState(() {
            _loading = false;
            _error = '$e';
            _detail = e is QuarkError ? e.detail : null;
          });
        }
      } finally {
        _retrying = false;
      }
    });
  }

  Future<void> _save() async {
    final secs = _pos.inSeconds;
    if (secs <= 0) return;
    final item = widget.item;
    final pct = _dur.inSeconds > 0
        ? (secs * 100 / _dur.inSeconds).clamp(0, 100).round()
        : item.progress;
    final patch = <String, dynamic>{'pos': secs, 'prog': pct};
    if (item.type == ST.tv) {
      final ep = _cur?.episode;
      if (ep != null && ep > item.seenEps) patch['seen'] = ep;
    }
    try {
      await App.I.repo.upsert(item.withMeta(patch));
    } catch (_) {}
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    _uiTimer?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _save();
    _player.dispose();
    _native.invokeMethod('setBrightness', {'value': -1});
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
    super.dispose();
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    final h = d.inHours;
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  void _showUiNow() {
    if (_locked) return;
    if (!_showUi) setState(() => _showUi = true);
    _uiTimer?.cancel();
    _uiTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _showUi && !_locked && !_loading) {
        setState(() => _showUi = false);
      }
    });
  }

  void _toggleUi() {
    if (_locked) return;
    if (_showUi) {
      _uiTimer?.cancel();
      setState(() => _showUi = false);
    } else {
      _showUiNow();
    }
  }

  void _seekBy(int seconds) {
    if (_dur.inMilliseconds <= 0) return;
    var ms = _pos.inMilliseconds + seconds * 1000;
    if (ms < 0) ms = 0;
    if (ms > _dur.inMilliseconds) ms = _dur.inMilliseconds;
    _player.seek(Duration(milliseconds: ms));
    setState(() => _gestureLabel = seconds > 0 ? '+$seconds 秒' : '$seconds 秒');
    _flashGesture();
  }

  void _flashGesture() {
    setState(() => _gestureVisible = true);
    Timer(const Duration(milliseconds: 700), () {
      if (mounted) setState(() => _gestureVisible = false);
    });
  }

  void _onHDragStart(DragStartDetails d) {
    if (_locked) return;
    _dragStartPos = _pos;
    _dragDx = 0;
    _seekValue = null;
  }

  void _onHDragUpdate(DragUpdateDetails d) {
    if (_locked || _dur.inMilliseconds <= 0) return;
    _dragDx += d.delta.dx;
    final w = MediaQuery.of(context).size.width;
    final deltaMs = (w <= 0 ? 0 : (_dragDx / w) * 120000).round();
    var ms = _dragStartPos.inMilliseconds + deltaMs;
    if (ms < 0) ms = 0;
    if (ms > _dur.inMilliseconds) ms = _dur.inMilliseconds;
    _seekValue = ms / _dur.inMilliseconds;
    setState(() {
      _gestureLabel = '${_fmt(Duration(milliseconds: ms))} / ${_fmt(_dur)}';
      _gestureVisible = true;
    });
  }

  void _onHDragEnd(DragEndDetails d) {
    if (_seekValue != null && _dur.inMilliseconds > 0) {
      _player.seek(Duration(milliseconds: (_seekValue! * _dur.inMilliseconds).round()));
    }
    _seekValue = null;
    _gestureVisible = false;
    if (mounted) setState(() {});
  }

  void _onVDragStart(DragStartDetails d) {
    if (_locked) return;
    _dragDy = 0;
    _volBase = _vol;
    _brightBase = _bright < 0 ? 0.5 : _bright;
    _dragLeft = d.localPosition.dx < MediaQuery.of(context).size.width / 2;
  }

  void _onVDragUpdate(DragUpdateDetails d) {
    if (_locked) return;
    _dragDy += d.delta.dy;
    final h = MediaQuery.of(context).size.height;
    final frac = h <= 0 ? 0.0 : (-_dragDy / h);
    if (_dragLeft) {
      final v = (_brightBase + frac).clamp(0.01, 1.0);
      _bright = v;
      _native.invokeMethod('setBrightness', {'value': v});
      setState(() {
        _gestureLabel = '亮度 ${(v * 100).round()}%';
        _gestureVisible = true;
      });
    } else {
      final v = (_volBase + frac * 100).clamp(0.0, 100.0);
      _player.setVolume(v);
      setState(() {
        _gestureLabel = '音量 ${v.round()}%';
        _gestureVisible = true;
      });
    }
  }

  void _onVDragEnd(DragEndDetails d) {
    _gestureVisible = false;
    if (mounted) setState(() {});
  }

  // ---------------- 弹窗 ----------------

  Future<void> _pickQuality() async {
    final stream = _stream;
    if (stream == null || stream.variants.isEmpty) {
      toast(context, '当前没有更多清晰度');
      return;
    }
    final all = <QuarkVariant>[];
    if (stream.variants.length > 1) {
      all.addAll(stream.variants);
    } else {
      all.addAll(stream.variants);
    }
    final v = await showModalBottomSheet<QuarkVariant>(
      context: context,
      backgroundColor: const Color(0xFF181818),
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text('清晰度', style: TextStyle(color: Colors.white, fontSize: 15)),
            ),
            ...all.map((x) => ListTile(
                  dense: true,
                  title: Text(x.label,
                      style: TextStyle(
                          color: x.resolution == _variant?.resolution
                              ? C.accent
                              : Colors.white)),
                  subtitle: x.detail.isEmpty ? null : Text(x.detail),
                  trailing: x.resolution == _variant?.resolution
                      ? const Icon(Icons.check, color: C.accent)
                      : null,
                  onTap: () => Navigator.pop(context, x),
                )),
          ],
        ),
      ),
    );
    if (v != null && v.resolution != _variant?.resolution) {
      Settings.setString('playerQuality', v.resolution);
      await _playVariant(v, keepPosition: true);
    }
  }

  Future<void> _pickEpisode() async {
    if (_episodes.isEmpty) {
      toast(context, '没有可选的剧集');
      return;
    }
    final e = await showModalBottomSheet<CloudEntry>(
      context: context,
      backgroundColor: const Color(0xFF181818),
      builder: (_) => SafeArea(
        child: SizedBox(
          height: MediaQuery.of(context).size.height * 0.6,
          child: ListView(
            children: [
              const Padding(
                padding: EdgeInsets.all(14),
                child: Text('选集', style: TextStyle(color: Colors.white, fontSize: 15)),
              ),
              ..._episodes.map((ep) => ListTile(
                    dense: true,
                    title: Text(
                      ep.episode != null ? '第 ${ep.episode} 集' : ep.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: ep.fid == _cur?.fid ? C.accent : Colors.white),
                    ),
                    subtitle: ep.episode != null
                        ? Text(ep.name,
                            maxLines: 1, overflow: TextOverflow.ellipsis)
                        : null,
                    trailing: ep.fid == _cur?.fid
                        ? const Icon(Icons.play_arrow, color: C.accent)
                        : null,
                    onTap: () => Navigator.pop(context, ep),
                  )),
            ],
          ),
        ),
      ),
    );
    if (e != null) await _openEpisode(e);
  }

  Future<void> _pickAudio() async {
    final list = _tracks.audio.where((t) => t.id != 'no').toList();
    if (list.isEmpty) {
      toast(context, '没有可切换的音轨');
      return;
    }
    final t = await showModalBottomSheet<AudioTrack>(
      context: context,
      backgroundColor: const Color(0xFF181818),
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text('音轨', style: TextStyle(color: Colors.white, fontSize: 15)),
            ),
            ...list.map((x) => ListTile(
                  dense: true,
                  title: Text(
                    x.title ?? x.language ?? (x.id == 'auto' ? '自动' : '音轨 ${x.id}'),
                    style: const TextStyle(color: Colors.white),
                  ),
                  subtitle: x.language == null ? null : Text(x.language!),
                  onTap: () => Navigator.pop(context, x),
                )),
          ],
        ),
      ),
    );
    if (t != null) await _player.setAudioTrack(t);
  }

  Future<void> _pickSubtitle() async {
    final embedded =
        _tracks.subtitle.where((t) => t.id != 'auto' && t.id != 'no').toList();
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xFF181818),
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text('字幕', style: TextStyle(color: Colors.white, fontSize: 15)),
            ),
            ListTile(
              dense: true,
              title: const Text('关闭字幕', style: TextStyle(color: Colors.white)),
              trailing: _track.subtitle.id == 'no'
                  ? const Icon(Icons.check, color: C.accent)
                  : null,
              onTap: () => Navigator.pop(context, 'no'),
            ),
            ListTile(
              dense: true,
              title: const Text('自动', style: TextStyle(color: Colors.white)),
              trailing: _track.subtitle.id == 'auto'
                  ? const Icon(Icons.check, color: C.accent)
                  : null,
              onTap: () => Navigator.pop(context, 'auto'),
            ),
            ...embedded.map((t) => ListTile(
                  dense: true,
                  title: Text(
                    t.title ?? t.language ?? '内嵌字幕 ${t.id}',
                    style: const TextStyle(color: Colors.white),
                  ),
                  trailing: _track.subtitle.id == t.id
                      ? const Icon(Icons.check, color: C.accent)
                      : null,
                  onTap: () => Navigator.pop(context, 'emb:${t.id}'),
                )),
            ListTile(
              dense: true,
              leading: const Icon(Icons.folder_open, color: Colors.white70),
              title: const Text('本地字幕文件…', style: TextStyle(color: Colors.white)),
              onTap: () => Navigator.pop(context, 'local'),
            ),
            if (Settings.getBool('playerOnlineSub') ?? true)
              ListTile(
                dense: true,
                leading: const Icon(Icons.subtitles_outlined, color: Colors.white70),
                title: const Text('在线搜索字幕…', style: TextStyle(color: Colors.white)),
                onTap: () => Navigator.pop(context, 'online'),
              ),
          ],
        ),
      ),
    );
    if (action == null) return;
    if (action == 'no') {
      await _player.setSubtitleTrack(SubtitleTrack.no());
      _subtitleLabel = null;
    } else if (action == 'auto') {
      await _player.setSubtitleTrack(SubtitleTrack.auto());
      _subtitleLabel = null;
    } else if (action.startsWith('emb:')) {
      final id = action.substring(4);
      final t = embedded.firstWhere((x) => x.id == id, orElse: () => embedded.first);
      await _player.setSubtitleTrack(t);
      _subtitleLabel = t.title ?? t.language ?? '内嵌字幕';
    } else if (action == 'local') {
      await _pickLocalSubtitle();
    } else if (action == 'online') {
      await _pickOnlineSubtitle();
    }
    if (mounted) setState(() {});
  }

  Future<void> _pickLocalSubtitle() async {
    final res = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['srt', 'ass', 'ssa', 'vtt'],
    );
    final f = res.firstOrNull;
    if (f == null) return;
    final bytes = await f.readAsBytes();
    if (bytes.isEmpty) {
      toast(context, '没有读到字幕文件内容');
      return;
    }
    await _applySubtitleText(_decodeSub(bytes), f.name);
  }

  String _decodeSub(List<int> bytes) {
    try {
      return utf8.decode(bytes);
    } catch (_) {}
    try {
      return gbk.decode(bytes);
    } catch (_) {}
    return latin1.decode(bytes, allowInvalid: true);
  }

  Future<void> _applySubtitleText(String text, String name) async {
    if (text.trim().isEmpty) {
      toast(context, '字幕内容是空的');
      return;
    }
    try {
      await _player.setSubtitleTrack(SubtitleTrack.data(text, title: name));
      _subtitleLabel = name;
      toast(context, '已加载字幕：$name');
      if (mounted) setState(() {});
      return;
    } catch (_) {}
    // data 方式失败时落到临时文件
    try {
      final dir = Directory.systemTemp.createTempSync('shijian_sub_');
      final ext = name.contains('.') ? name.split('.').last.toLowerCase() : 'srt';
      final file = File('${dir.path}/sub.$ext');
      await file.writeAsString(text);
      await _player.setSubtitleTrack(SubtitleTrack.uri(file.path, title: name));
      _subtitleLabel = name;
      toast(context, '已加载字幕：$name');
      if (mounted) setState(() {});
    } catch (e) {
      toast(context, '加载字幕失败：$e');
    }
  }

  Future<void> _pickOnlineSubtitle() async {
    final query = await showDialog<String>(
      context: context,
      builder: (_) => const _OnlineSubDialog(),
    );
    if (query == null || query.trim().isEmpty) return;
    try {
      final list = await OnlineSubtitleService.search(
        query,
        season: _cur?.season,
        episode: _cur?.episode,
        year: _year(),
      );
      if (!mounted) return;
      if (list.isEmpty) {
        toast(context, '没有搜到匹配的字幕');
        return;
      }
      final sub = await showModalBottomSheet<OnlineSub>(
        context: context,
        backgroundColor: const Color(0xFF181818),
        builder: (_) => SafeArea(
          child: SizedBox(
            height: MediaQuery.of(context).size.height * 0.55,
            child: ListView(
              children: [
                Padding(
                  padding: const EdgeInsets.all(14),
                  child: Text('在线字幕（${list.length}）',
                      style: const TextStyle(color: Colors.white, fontSize: 15)),
                ),
                ...list.map((s) => ListTile(
                      dense: true,
                      title: Text(s.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white)),
                      subtitle: Text(s.label),
                      onTap: () => Navigator.pop(context, s),
                    )),
              ],
            ),
          ),
        ),
      );
      if (sub == null) return;
      final text = await OnlineSubtitleService.downloadText(sub.url);
      if (!mounted) return;
      if (text == null) {
        toast(context, '下载字幕失败');
        return;
      }
      await _applySubtitleText(text, '${sub.name}.${sub.ext}');
    } catch (e) {
      if (mounted) toast(context, '搜索字幕失败：$e');
    }
  }

  Future<void> _pickSpeed() async {
    final v = await showModalBottomSheet<double>(
      context: context,
      backgroundColor: const Color(0xFF181818),
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text('倍速', style: TextStyle(color: Colors.white, fontSize: 15)),
            ),
            ...const [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0].map((s) => ListTile(
                  dense: true,
                  title: Text('${s}x',
                      style: TextStyle(
                          color: (s - _speed).abs() < 0.01
                              ? C.accent
                              : Colors.white)),
                  trailing: (s - _speed).abs() < 0.01
                      ? const Icon(Icons.check, color: C.accent)
                      : null,
                  onTap: () => Navigator.pop(context, s),
                )),
          ],
        ),
      ),
    );
    if (v == null) return;
    await _player.setRate(v);
    Settings.setDouble('playerRate', v);
    _speed = v;
    if (mounted) setState(() {});
  }

  Future<void> _pickAspect() async {
    final v = await showModalBottomSheet<BoxFit>(
      context: context,
      backgroundColor: const Color(0xFF181818),
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.all(14),
              child: Text('画面比例', style: TextStyle(color: Colors.white, fontSize: 15)),
            ),
            ListTile(
              dense: true,
              title: const Text('适应画面', style: TextStyle(color: Colors.white)),
              trailing: _fit == BoxFit.contain ? const Icon(Icons.check, color: C.accent) : null,
              onTap: () => Navigator.pop(context, BoxFit.contain),
            ),
            ListTile(
              dense: true,
              title: const Text('铺满裁切', style: TextStyle(color: Colors.white)),
              trailing: _fit == BoxFit.cover ? const Icon(Icons.check, color: C.accent) : null,
              onTap: () => Navigator.pop(context, BoxFit.cover),
            ),
            ListTile(
              dense: true,
              title: const Text('拉伸填充', style: TextStyle(color: Colors.white)),
              trailing: _fit == BoxFit.fill ? const Icon(Icons.check, color: C.accent) : null,
              onTap: () => Navigator.pop(context, BoxFit.fill),
            ),
          ],
        ),
      ),
    );
    if (v != null && mounted) setState(() => _fit = v);
  }

  Future<void> _pip() async {
    try {
      await _native.invokeMethod('enterPip');
    } catch (_) {}
  }

  void _webPlayer() {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => WebPlayerPage(
        title: widget.item.title,
        fid: _cur?.fid ?? widget.entry?.fid,
      ),
    ));
  }

  void _lock() {
    setState(() {
      _locked = true;
      _showUi = false;
    });
  }

  // ---------------- 画面 ----------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: _error != null ? _errorView() : _playerView(),
    );
  }

  Widget _errorView() {
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            const SizedBox(height: 24),
            const Icon(Icons.error_outline, color: Colors.white54, size: 42),
            const SizedBox(height: 12),
            Text(_error ?? '',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70, fontSize: 14)),
            const SizedBox(height: 18),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: () {
                    _retried = 0;
                    _start();
                  },
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('重试'),
                ),
                FilledButton.tonalIcon(
                  onPressed: _webPlayer,
                  icon: const Icon(Icons.public, size: 18),
                  label: const Text('用夸克网页播放器打开'),
                ),
              ],
            ),
            if ((_detail ?? '').isNotEmpty) ...[
              const SizedBox(height: 18),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.white10,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('尝试记录（截图发我就能定位）',
                        style: TextStyle(color: Colors.white54, fontSize: 11)),
                    const SizedBox(height: 6),
                    SelectableText(_detail!,
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 10.5, height: 1.5)),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _playerView() {
    final ratio = _dur.inMilliseconds == 0
        ? 0.0
        : (_pos.inMilliseconds / _dur.inMilliseconds).clamp(0.0, 1.0);
    final sliderValue = _seekValue ?? ratio;
    return Stack(
      children: [
        Positioned.fill(
          child: Center(
            child: Video(
              controller: _controller,
              fit: _fit,
              controls: NoVideoControls,
            ),
          ),
        ),
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _toggleUi,
            onDoubleTap: () {
              final w = MediaQuery.of(context).size.width;
              final dx = _lastTapDx;
              if (dx < w * 0.38) {
                _seekBy(-10);
              } else if (dx > w * 0.62) {
                _seekBy(10);
              } else {
                _player.playOrPause();
              }
            },
            onDoubleTapDown: (d) => _lastTapDx = d.localPosition.dx,
            onHorizontalDragStart: _onHDragStart,
            onHorizontalDragUpdate: _onHDragUpdate,
            onHorizontalDragEnd: _onHDragEnd,
            onVerticalDragStart: _onVDragStart,
            onVerticalDragUpdate: _onVDragUpdate,
            onVerticalDragEnd: _onVDragEnd,
            child: const SizedBox.expand(),
          ),
        ),
        if (_loading || _buffering)
          const Positioned.fill(
            child: IgnorePointer(
              child: Center(
                child: CircularProgressIndicator(color: Colors.white),
              ),
            ),
          ),
        if (_gestureVisible)
          Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(_gestureLabel,
                  style: const TextStyle(color: Colors.white, fontSize: 16)),
            ),
          ),
        if (!_playing && !_loading && _error == null)
          IgnorePointer(
            child: Center(
              child: Icon(Icons.play_arrow_rounded,
                  size: 72, color: Colors.white.withOpacity(0.7)),
            ),
          ),
        if (_showUi && !_locked) ..._uiLayers(sliderValue),
        if (_showStats && !_locked) _statsOverlay(),
        if (_locked)
          Positioned(
            right: 12,
            top: 0,
            bottom: 0,
            child: Center(
              child: SafeArea(
                child: IconButton(
                  icon: const Icon(Icons.lock, color: Colors.white70),
                  onPressed: () => setState(() {
                    _locked = false;
                    _showUiNow();
                  }),
                ),
              ),
            ),
          ),
      ],
    );
  }

  double _lastTapDx = 0;

  List<Widget> _uiLayers(double sliderValue) {
    return [
      Positioned(
        top: 0,
        left: 0,
        right: 0,
        child: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.black87, Colors.transparent],
            ),
          ),
          child: SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              child: Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back, color: Colors.white),
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.item.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                              fontWeight: FontWeight.w600),
                        ),
                        if (_cur?.episode != null)
                          Text(
                            '第 ${_cur!.episode} 集'
                            '${_variant != null ? ' · ${_variant!.label}' : ''}',
                            style: const TextStyle(
                                color: Colors.white60, fontSize: 11),
                          ),
                      ],
                    ),
                  ),
                  TextButton(
                    onPressed: _pickQuality,
                    child: Text(
                      _variant?.label ?? '清晰度',
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                    ),
                  ),
                  IconButton(
                    tooltip: '统计信息',
                    icon: const Icon(Icons.info_outline, color: Colors.white70),
                    onPressed: () => setState(() => _showStats = !_showStats),
                  ),
                  IconButton(
                    tooltip: '更多',
                    icon: const Icon(Icons.more_vert, color: Colors.white),
                    onPressed: _showMore,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
      Positioned(
        left: 0,
        right: 0,
        bottom: 0,
        child: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.bottomCenter,
              end: Alignment.topCenter,
              colors: [Colors.black87, Colors.transparent],
            ),
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      IconButton(
                        icon: Icon(
                          _playing
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          color: Colors.white,
                          size: 28,
                        ),
                        onPressed: () => _player.playOrPause(),
                      ),
                      Text(_fmt(_pos),
                          style: const TextStyle(
                              color: Colors.white70, fontSize: 12)),
                      const SizedBox(width: 6),
                      Expanded(
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            trackHeight: 3,
                            thumbShape: const RoundSliderThumbShape(
                                enabledThumbRadius: 6),
                            overlayShape: const RoundSliderOverlayShape(
                                overlayRadius: 12),
                          ),
                          child: Slider(
                            value: sliderValue,
                            activeColor: C.accent,
                            inactiveColor: Colors.white24,
                            onChanged: (v) => setState(() => _seekValue = v),
                            onChangeEnd: (v) {
                              if (_dur.inMilliseconds > 0) {
                                _player.seek(Duration(
                                    milliseconds:
                                        (v * _dur.inMilliseconds).round()));
                              }
                              setState(() => _seekValue = null);
                            },
                          ),
                        ),
                      ),
                      Text(_fmt(_dur),
                          style: const TextStyle(
                              color: Colors.white70, fontSize: 12)),
                      IconButton(
                        icon: const Icon(Icons.screen_rotation,
                            color: Colors.white70, size: 22),
                        onPressed: _rotate,
                      ),
                    ],
                  ),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _tool(Icons.hd_outlined, '清晰度', _pickQuality),
                        _tool(Icons.subtitles_outlined, '字幕', _pickSubtitle),
                        _tool(Icons.audiotrack_outlined, '音轨', _pickAudio),
                        _tool(Icons.playlist_play, '选集', _pickEpisode),
                        _tool(Icons.speed, '倍速', _pickSpeed),
                        _tool(Icons.aspect_ratio, '画面', _pickAspect),
                        _tool(Icons.picture_in_picture_alt, '小窗', _pip),
                        _tool(Icons.public, '网页', () async => _webPlayer()),
                        _tool(Icons.screen_lock_rotation, '锁定', () async => _lock()),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ];
  }

  Widget _tool(IconData icon, String label, Future<void> Function() onTap) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white, size: 22),
            const SizedBox(height: 3),
            Text(label,
                style: const TextStyle(color: Colors.white70, fontSize: 10.5)),
          ],
        ),
      ),
    );
  }

  void _rotate() {
    final landscape = MediaQuery.of(context).size.width >
        MediaQuery.of(context).size.height;
    SystemChrome.setPreferredOrientations(
      landscape
          ? const [DeviceOrientation.portraitUp]
          : const [
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ],
    );
  }

  void _showMore() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF181818),
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              dense: true,
              leading: const Icon(Icons.public, color: Colors.white70),
              title: const Text('用夸克网页播放器打开',
                  style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(context);
                _webPlayer();
              },
            ),
            ListTile(
              dense: true,
              leading: Icon(
                  _showStats ? Icons.visibility_off : Icons.analytics_outlined,
                  color: Colors.white70),
              title: Text(_showStats ? '关闭统计信息' : '显示统计信息',
                  style: const TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(context);
                setState(() => _showStats = !_showStats);
              },
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.screen_lock_rotation, color: Colors.white70),
              title: const Text('锁定屏幕', style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(context);
                _lock();
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _statsOverlay() {
    final v = _variant;
    final lines = <String>[
      '位置 ${_fmt(_pos)} / ${_fmt(_dur)}   倍速 ${_speed}x',
      if (_cur != null) '文件 ${_cur!.name}',
      if (v != null) '清晰度 ${v.detail.isEmpty ? v.label : v.detail}',
      if (v != null && v.size > 0) '大小 ${fmtBytes(v.size)}',
      if (_player.state.width != null && _player.state.height != null)
        '画面 ${_player.state.width}x${_player.state.height}',
      '缓冲 ${_buffering ? '中' : '正常'}   音量 ${_vol.round()}%',
      if (_subtitleLabel != null) '字幕 $_subtitleLabel',
      if (_track.audio.id != 'auto') '音轨 ${_track.audio.title ?? _track.audio.language ?? _track.audio.id}',
    ];
    return Positioned(
      top: 60,
      left: 12,
      child: IgnorePointer(
        child: Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: Colors.black54,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: lines
                .map((l) => Text(l,
                    style: const TextStyle(color: Colors.white70, fontSize: 10.5)))
                .toList(),
          ),
        ),
      ),
    );
  }
}

/// 在线字幕搜索关键词输入。
class _OnlineSubDialog extends StatefulWidget {
  const _OnlineSubDialog();

  @override
  State<_OnlineSubDialog> createState() => _OnlineSubDialogState();
}

class _OnlineSubDialogState extends State<_OnlineSubDialog> {
  final _c = TextEditingController();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: const Color(0xFF181818),
      title: const Text('在线搜索字幕', style: TextStyle(color: Colors.white, fontSize: 16)),
      content: TextField(
        controller: _c,
        autofocus: true,
        style: const TextStyle(color: Colors.white),
        decoration: const InputDecoration(
          hintText: '片名 / 片名+集号（例如：三体 S01E01）',
          hintStyle: TextStyle(color: Colors.white38),
        ),
        onSubmitted: (v) => Navigator.pop(context, v),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _c.text),
          child: const Text('搜索'),
        ),
      ],
    );
  }
}
