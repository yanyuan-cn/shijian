import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../core/model.dart';
import '../../data/app_state.dart';
import '../../data/cloud_index.dart';
import '../../data/quark.dart';
import '../kit.dart';
import '../theme.dart';
import 'web_player_page.dart';

/// 网盘视频播放页：直链播放 + 进度记忆（每 15 秒落一次库）。
class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required this.item,
    this.entry,
  });

  final Item item;

  /// 指定要播的某个网盘文件；为空则按已看集数自动取下一集。
  final CloudEntry? entry;

  static Future<void> open(BuildContext ctx, Item item,
      {CloudEntry? entry}) async {
    await Navigator.of(ctx).push(MaterialPageRoute(
      builder: (_) => PlayerPage(item: item, entry: entry),
    ));
  }

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  late final Player _player = Player();
  late final VideoController _controller = VideoController(_player);

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<bool>? _playSub;
  StreamSubscription<String>? _errSub;
  bool _retrying = false;
  int _retried = 0;
  Timer? _saveTimer;
  bool _loading = true;
  String? _error;
  String? _detail;

  /// 夸克 CDN 要求带 Referer，否则可能 403；Cookie 见 [QuarkApi.playHeaders]。
  static const Map<String, String> _headers = {
    'Referer': 'https://pan.quark.cn/',
    'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
        'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
  };
  bool _playing = true;
  double _speed = 1.0;
  Duration _pos = Duration.zero;
  Duration _dur = Duration.zero;

  /// 当前播放的网盘条目（网页播放器要用它的 fid）
  CloudEntry? _cur;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    try {
      final item = widget.item;
      final entry = widget.entry ??
          CloudIndex.nextEpisode(
            item.title,
            item.metaInt('season') == 0 ? null : item.metaInt('season'),
            item.seenEps,
            year: item.year == null ? null : int.tryParse(item.year!),
          );
      if (entry == null) {
        setState(() {
          _loading = false;
          _error = '网盘里没找到这个的资源，先去「网盘」里扫一次目录。';
        });
        return;
      }
      _cur = entry;
      final url = await QuarkApi.fetchPlaybackUrl(entry.fid);
      if (url.isEmpty) {
        setState(() {
          _loading = false;
          _error = '取播放地址失败（会员或直链额度问题），稍后再试。';
        });
        return;
      }
      await _player.open(Media(url, httpHeaders: QuarkApi.playHeaders));
      // 续播：之前看到第几秒
      final resume = item.metaInt('pos');
      if (resume > 3) {
        await _player.seek(Duration(seconds: resume));
      }
      _posSub = _player.stream.position.listen((p) {
        _pos = p;
        if (mounted) setState(() {});
      });
      _player.stream.duration.listen((d) {
        _dur = d;
        if (mounted) setState(() {});
      });
      _playSub = _player.stream.playing.listen((v) {
        if (mounted) setState(() => _playing = v);
      });
      // 直链几十分钟就过期：出错就重取一次，从当前进度接着放
      _errSub = _player.stream.error.listen((_) => _retry(entry));
      // 每 15 秒记一次进度
      _saveTimer = Timer.periodic(const Duration(seconds: 15), (_) => _save());
      setState(() => _loading = false);
    } catch (e) {
      setState(() {
        _loading = false;
        _error = '$e';
        _detail = e is QuarkError ? e.detail : null;
      });
    }
  }

  /// 直链过期 → 重新取地址 → seek 回原位置。最多连续重试 4 次，避免死循环。
  Future<void> _retry(CloudEntry entry) async {
    if (_retrying || _retried >= 4) return;
    _retrying = true;
    _retried++;
    final at = _pos;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 600));
      final url = await QuarkApi.fetchPlaybackUrl(entry.fid);
      if (url.isEmpty) return;
      await _player.open(Media(url, httpHeaders: _headers));
      await _player.seek(at);
      if (mounted) {
        toast(context, '直链过期，已自动重新取地址');
        setState(() {});
      }
    } catch (_) {
      // 下一次错误再试
    } finally {
      _retrying = false;
    }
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
      final ep = widget.entry?.episode;
      if (ep != null && ep > item.seenEps) patch['seen'] = ep;
    }
    try {
      await App.I.repo.upsert(item.withMeta(patch));
    } catch (_) {}
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    _posSub?.cancel();
    _playSub?.cancel();
    _errSub?.cancel();
    _save();
    _player.dispose();
    super.dispose();
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    final h = d.inHours;
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(widget.item.title, maxLines: 1),
        actions: [
          IconButton(
            tooltip: '用夸克网页播放器打开',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => WebPlayerPage(
                  title: widget.item.title,
                  fid: _cur?.fid ?? widget.entry?.fid,
                ),
              ),
            ),
            icon: const Icon(Icons.public),
          ),
          TextButton(
            onPressed: () {
              _speed = _speed >= 2.0 ? 1.0 : _speed + 0.5;
              _player.setRate(_speed);
              setState(() {});
            },
            child: Text('${_speed}x',
                style: const TextStyle(color: Colors.white)),
          ),
        ],
      ),
      body: _body(),
    );
  }

  Widget _body() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            children: [
              Text(_error!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white70, fontSize: 14)),
              const SizedBox(height: 18),
              FilledButton.icon(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => WebPlayerPage(
                      title: widget.item.title,
                      fid: _cur?.fid ?? widget.entry?.fid,
                    ),
                  ),
                ),
                icon: const Icon(Icons.public, size: 18),
                label: const Text('用夸克网页播放器打开'),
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
                          style:
                              TextStyle(color: Colors.white54, fontSize: 11)),
                      const SizedBox(height: 6),
                      SelectableText(_detail!,
                          style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 10.5,
                              height: 1.5)),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }
    return Column(
      children: [
        Expanded(
          child: Stack(
            alignment: Alignment.center,
            children: [
              // media_kit 自带控制条（进度/音量/倍速/全屏）
              Video(controller: _controller),
              // 点一下暂停/继续
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: () => _player.playOrPause(),
                  child: _playing
                      ? const SizedBox.shrink()
                      : Container(
                          color: Colors.black38,
                          alignment: Alignment.center,
                          child: const Icon(Icons.play_arrow_rounded,
                              size: 72, color: Colors.white70),
                        ),
                ),
              ),
            ],
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Row(
              children: [
                Text(_fmt(_pos),
                    style: const TextStyle(color: Colors.white70, fontSize: 12)),
                const SizedBox(width: 10),
                Expanded(
                  child: Slider(
                    value: _dur.inMilliseconds == 0
                        ? 0
                        : (_pos.inMilliseconds / _dur.inMilliseconds)
                            .clamp(0.0, 1.0),
                    onChanged: (v) => _player.seek(Duration(
                        milliseconds:
                            (v * _dur.inMilliseconds).round())),
                  ),
                ),
                Text(_fmt(_dur),
                    style: const TextStyle(color: Colors.white70, fontSize: 12)),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
