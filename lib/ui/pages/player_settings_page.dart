import 'dart:async';

import 'package:flutter/material.dart';
import 'package:api/api.dart' hide Media;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../data/engine.dart';
import '../../data/quark.dart';
import '../../data/settings.dart';
import '../kit.dart';
import '../theme.dart';
import 'quark_login_page.dart';

/// 「影视播放设置」：引擎（网盘直连） + 播放器偏好。
///
/// 引擎来源：Ghosten Player 的 lib-api（Go 服务 + 各家网盘驱动），
/// 它替我们处理夸克的体积上限、转码参数、防盗链这些坑。
class PlayerSettingsPage extends StatefulWidget {
  const PlayerSettingsPage({super.key});

  @override
  State<PlayerSettingsPage> createState() => _PlayerSettingsPageState();
}

class _PlayerSettingsPageState extends State<PlayerSettingsPage> {
  bool _busy = false;
  String _status = '';
  List<String> _drivers = const [];

  double get _rate => Settings.getDouble('playerRate') ?? 1.0;
  bool get _autoNext => Settings.getBool('playerAutoNext') ?? true;
  bool get _resume => Settings.getBool('playerResume') ?? true;
  int get _skipIntro => Settings.getInt('playerSkipIntro') ?? 0;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    setState(() => _busy = true);
    final ok = await Engine.init();
    final ds = await Engine.drivers();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = ok ? '已启动 · ${Engine.portText}' : (Engine.lastError ?? '未启动');
      _drivers = ds.map((d) => '${d.name}（${d.type.name}）').toList();
    });
  }

  Future<void> _addQuark() async {
    // 先登录拿 Cookie（开夸克自己的网页，扫码/账号密码都行）
    final cookie = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const QuarkLoginPage()),
    );
    if (!mounted) return;
    if (cookie == null || cookie.trim().isEmpty) return;
    await QuarkApi.setCookie(cookie.trim());
    if (!mounted) return;
    setState(() {
      _busy = true;
      _status = '正在添加夸克驱动…';
    });
    final id = await Engine.ensureQuark(cookie: cookie.trim());
    if (!mounted) return;
    setState(() {
      _busy = false;
      _status = id == null
          ? (Engine.lastError ?? '添加失败')
          : '夸克驱动就绪（id=$id）';
    });
    await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: C.bg,
      appBar: AppBar(
        backgroundColor: C.bar,
        title: const Text('影视播放设置', style: TextStyle(fontSize: 16)),
        elevation: 0,
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 40),
        children: [
          _section('网盘引擎'),
          _card([
            _row('状态', _busy ? '启动中…' : _status),
            const SizedBox(height: 10),
            Row(children: [
              FilledButton(
                onPressed: _busy ? null : _refresh,
                child: const Text('重启引擎'),
              ),
              const SizedBox(width: 10),
              OutlinedButton(
                onPressed: _busy ? null : _addQuark,
                child: const Text('添加夸克'),
              ),
            ]),
            const SizedBox(height: 8),
            Text(
              '引擎是随 App 打包的本地服务：它自己去连网盘、拿直链、必要时把流转发出来，'
              '所以夸克的「单文件体积上限」和「转码参数」都不用我们猜了。',
              style: TextStyle(color: C.text3, fontSize: 11.5, height: 1.5),
            ),
          ]),
          const SizedBox(height: 8),
          _card([
            _row('已接入', _drivers.isEmpty ? '还没有（先点上面的「添加夸克」）' : _drivers.join('\n')),
            const SizedBox(height: 12),
            FilledButton.tonal(
              onPressed: _busy
                  ? null
                  : () => Navigator.of(context).push(
                        MaterialPageRoute(
                            builder: (_) => const EngineBrowserPage()),
                      ),
              child: const Text('浏览网盘影视库'),
            ),
          ]),
          _section('播放'),
          _card([
            _slider(
              '默认倍速',
              '${_rate.toStringAsFixed(2)}x',
              _rate,
              0.5,
              3.0,
              (v) async {
                await Settings.setDouble('playerRate', v);
                setState(() {});
              },
            ),
            const Divider(color: C.line, height: 24),
            _switchRow('播完自动下一集', _autoNext, (v) async {
              await Settings.setBool('playerAutoNext', v);
              setState(() {});
            }),
            const Divider(color: C.line, height: 24),
            _switchRow('记住播放进度', _resume, (v) async {
              await Settings.setBool('playerResume', v);
              setState(() {});
            }),
            const Divider(color: C.line, height: 24),
            _slider(
              '跳过片头',
              _skipIntro == 0 ? '关闭' : '$_skipIntro 秒',
              _skipIntro.toDouble(),
              0,
              180,
              (v) async {
                await Settings.setInt('playerSkipIntro', v.round());
                setState(() {});
              },
            ),
          ]),
          _section('诊断'),
          _card([
            SelectableText(
              Engine.lastError ?? '无',
              style: const TextStyle(
                  color: C.text2, fontSize: 11.5, height: 1.5),
            ),
          ]),
        ],
      ),
    );
  }

  Widget _section(String t) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
        child: Text(t, style: const TextStyle(color: C.text3, fontSize: 12)),
      );

  Widget _card(List<Widget> children) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: C.panel,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: C.line),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      );

  Widget _row(String k, String v) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Text(k, style: const TextStyle(color: C.text2, fontSize: 13)),
          ),
          Expanded(
            child: Text(v,
                style: const TextStyle(color: C.text, fontSize: 13, height: 1.4)),
          ),
        ],
      );

  Widget _switchRow(String label, bool value, ValueChanged<bool> onChanged) =>
      Row(
        children: [
          Expanded(
            child: Text(label,
                style: const TextStyle(color: C.text, fontSize: 14)),
          ),
          Switch(value: value, onChanged: onChanged),
        ],
      );

  Widget _slider(String label, String valueText, double value, double min,
          double max, ValueChanged<double> onChanged) =>
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(label,
                    style: const TextStyle(color: C.text, fontSize: 14)),
              ),
              Text(valueText,
                  style: const TextStyle(color: C.accent, fontSize: 13)),
            ],
          ),
          Slider(
            value: value.clamp(min, max),
            min: min,
            max: max,
            divisions: ((max - min) * 2).round(),
            onChanged: onChanged,
          ),
        ],
      );
}

/// 引擎浏览：直接看网盘目录并播放（验证引擎能不能出片）
class EngineBrowserPage extends StatefulWidget {
  const EngineBrowserPage({super.key});

  @override
  State<EngineBrowserPage> createState() => _EngineBrowserPageState();
}

class _EngineBrowserPageState extends State<EngineBrowserPage> {
  int? _driverId;
  String _path = '';
  String _title = '网盘影视库';
  List<(String, String, bool, String, String)> _rows = const [];
  bool _busy = true;
  String _err = '';
  final List<(String, String)> _stack = [];

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    try {
      final id = await Engine.ensureQuark();
      if (!mounted) return;
      if (id == null) {
        setState(() {
          _busy = false;
          _err = Engine.lastError ?? '没有可用的夸克驱动，先回上一页「添加夸克」';
        });
        return;
      }
      _driverId = id;
      await _open('');
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _err = '启动失败：$e';
        });
      }
    }
  }

  Future<void> _open(String id) async {
    if (!mounted) return;
    setState(() {
      _busy = true;
      _err = '';
      _rows = const [];
    });
    var rows = <(String, String, bool, String, String)>[];
    var err = '';
    try {
      final list = await Engine.list(_driverId!, id);
      for (final f in list) {
        final isFolder = f.type == FileType.folder;
        final isVideo = f.category == FileCategory.video;
        if (!isFolder && !isVideo && !f.name.toLowerCase().endsWith('.mp4')) {
          continue;
        }
        final sub = isFolder
            ? '文件夹'
            : (f.size == null
                ? '视频'
                : '${(f.size! / 1024 / 1024).toStringAsFixed(0)} MB');
        rows.add((f.id, '${f.name}', isFolder, sub, '${f.url ?? ''}'));
      }
      if (list.isEmpty && Engine.lastError != null) err = Engine.lastError!;
    } catch (e) {
      err = '读取目录失败：$e';
    }
    if (!mounted) return;
    setState(() {
      _rows = rows;
      _path = id;
      _busy = false;
      _err = err;
    });
  }

  Widget _body() {
    if (_busy) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_err.isNotEmpty && _rows.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('打不开',
                style: TextStyle(color: C.text, fontSize: 15, fontWeight: FontWeight.w600)),
            const SizedBox(height: 10),
            SelectableText(_err,
                style: const TextStyle(color: C.danger, fontSize: 12, height: 1.6)),
            const SizedBox(height: 14),
            const Text('引擎状态：',
                style: TextStyle(color: C.text3, fontSize: 11)),
            SelectableText('${Engine.portText.isEmpty ? '未启动' : Engine.portText}',
                style: const TextStyle(color: C.text2, fontSize: 11)),
          ],
        ),
      );
    }
    if (_rows.isEmpty) {
      return Center(
        child: Text('这个目录里没有文件夹或视频',
            style: TextStyle(color: C.text3, fontSize: 12)),
      );
    }
    return ListView.separated(
      itemCount: _rows.length,
      separatorBuilder: (_, __) =>
          Divider(color: C.line, height: 1, indent: 16, endIndent: 16),
      itemBuilder: (_, i) {
        final (fid, name, isFolder, sub, url) = _rows[i];
        return ListTile(
          leading: Icon(
            isFolder ? Icons.folder_outlined : Icons.play_circle_outline,
            color: isFolder ? C.accent : C.text2,
          ),
          title: Text(name,
              maxLines: 2, style: const TextStyle(color: C.text, fontSize: 14)),
          subtitle: Text(sub,
              style: const TextStyle(color: C.text3, fontSize: 11)),
          onTap: () async {
            if (isFolder) {
              _stack.add((_path, _title));
              setState(() => _title = name);
              await _open(fid);
              return;
            }
            try {
              final playUrl = url.isNotEmpty ? url : null;
              if (!mounted) return;
              if (playUrl == null) {
                toast(context, '这个文件引擎没给播放地址');
                return;
              }
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => EnginePlayerPage(title: name, url: playUrl),
                ),
              );
            } catch (e) {
              if (mounted) toast(context, '取地址失败：$e');
            }
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: C.bg,
      appBar: AppBar(
        backgroundColor: C.bar,
        elevation: 0,
        title: Text(_title, style: const TextStyle(fontSize: 15)),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () {
            if (_stack.isEmpty) {
              Navigator.of(context).pop();
            } else {
              final (id, name) = _stack.removeLast();
              setState(() => _title = name);
              _open(id);
            }
          },
        ),
      ),
      body: Builder(
        builder: (_) {
          // 页面构建出异常时不要变成灰屏，直接把错误摊开
          try {
            return _body();
          } catch (e, st) {
            return Padding(
              padding: const EdgeInsets.all(20),
              child: SingleChildScrollView(
                child: SelectableText('页面构建失败：$e\n\n$st',
                    style: const TextStyle(color: C.danger, fontSize: 11, height: 1.5)),
              ),
            );
          }
        },
      ),
    );
  }
}

/// 引擎播放器（media_kit / libmpv，开源）
///
/// 用 mpv 解码：原画直链能直接放，HLS 转码流也放得动；播放控制用 media_kit 自带的
/// AdaptiveVideoControls（手势进度、全屏、倍速都在里面）。
/// 进度按 [fid] 存在本地，回到详情页能看到看到哪了。
class EnginePlayerPage extends StatefulWidget {
  const EnginePlayerPage({
    super.key,
    required this.title,
    required this.url,
    this.fid,
    this.startAt,
  });

  final String title;
  final String url;
  final String? fid;
  final Duration? startAt;

  @override
  State<EnginePlayerPage> createState() => _EnginePlayerPageState();
}

class _EnginePlayerPageState extends State<EnginePlayerPage> {
  late final Player _player = Player(
    configuration: const PlayerConfiguration(
      title: '拾间',
      bufferSize: 32 * 1024 * 1024,
    ),
  );
  late final VideoController _controller = VideoController(_player);
  Timer? _ticker;
  bool _seeked = false;

  String get _key => 'pos:${widget.fid ?? widget.url}';

  @override
  void initState() {
    super.initState();
    _player.open(Media(widget.url));
    _player.setRate(Settings.getDouble('playerRate') ?? 1.0);
    _player.stream.duration.listen((d) {
      if (_seeked || d <= Duration.zero) return;
      _seeked = true;
      final saved = Settings.getInt(_key) ?? 0;
      final start = widget.startAt?.inSeconds ?? saved;
      if (start > 5 && start < d.inSeconds - 10) {
        _player.seek(Duration(seconds: start));
      }
    });
    _ticker = Timer.periodic(const Duration(seconds: 5), (_) => _save());
    _player.stream.completed.listen((done) {
      if (done) _save();
    });
  }

  void _save() {
    final p = _player.state.position.inSeconds;
    if (p > 0) Settings.setInt(_key, p);
  }

  @override
  void dispose() {
    _save();
    _ticker?.cancel();
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(widget.title, maxLines: 1),
        actions: [
          IconButton(
            tooltip: '倍速',
            icon: const Icon(Icons.speed),
            onPressed: () async {
              final r = await showModalBottomSheet<double>(
                context: context,
                backgroundColor: C.panel,
                builder: (_) => SafeArea(
                  child: Wrap(
                    children: [
                      for (final v in const [0.75, 1.0, 1.25, 1.5, 2.0])
                        ListTile(
                          title: Text('$v×',
                              style: const TextStyle(color: C.text, fontSize: 14)),
                          trailing: (Settings.getDouble('playerRate') ?? 1.0) == v
                              ? const Icon(Icons.check, color: C.accent, size: 18)
                              : null,
                          onTap: () => Navigator.of(context).pop(v),
                        ),
                    ],
                  ),
                ),
              );
              if (r != null) {
                await Settings.setDouble('playerRate', r);
                await _player.setRate(r);
                if (mounted) setState(() {});
              }
            },
          ),
        ],
      ),
      body: Center(child: Video(controller: _controller)),
    );
  }
}
