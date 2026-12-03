import 'dart:async';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/model.dart';
import '../../data/app_state.dart';
import '../../data/cloud_index.dart';
import '../../data/quark.dart';
import '../../data/settings.dart';
import '../kit.dart';
import '../theme.dart';
import 'player_page.dart';

/// 「我的 → 网盘（夸克）」：扫码登录、选目录、扫一遍建索引。
class QuarkPage extends StatefulWidget {
  const QuarkPage({super.key});

  @override
  State<QuarkPage> createState() => _QuarkPageState();
}

class _QuarkPageState extends State<QuarkPage> {
  bool _busy = false;

  String _fmtTime(int secs) {
    if (secs <= 0) return '还没扫过';
    final d = DateTime.fromMillisecondsSinceEpoch(secs * 1000);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.month}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final logged = QuarkApi.loggedIn;
    return Scaffold(
      backgroundColor: C.bg,
      appBar: AppBar(title: const Text('网盘（夸克）')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          _card(
            title: logged ? '已登录' : '未登录',
            sub: logged
                ? '扫码登录拿到的 cookie 大约能用 30 天，过期后重新扫一次'
                : '点下面的按钮，用夸克 App 扫码登录（只保存在本机）',
            child: Row(
              children: [
                if (!logged) ...[
                  FilledButton(
                    onPressed: _busy ? null : _login,
                    child: const Text('扫码登录'),
                  ),
                  const SizedBox(width: 10),
                  OutlinedButton(
                    onPressed: _busy ? null : _cookieLogin,
                    child: const Text('粘贴 Cookie'),
                  ),
                ] else ...[
                  OutlinedButton(
                    onPressed: _busy ? null : _pickFolder,
                    child: const Text('选目录'),
                  ),
                  const SizedBox(width: 10),
                  OutlinedButton(
                    onPressed: _busy ? null : _scan,
                    child: const Text('扫描资源'),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: _busy ? null : _logout,
                    child: Text('退出', style: TextStyle(color: C.danger)),
                  ),
                ],
              ],
            ),
          ),
          if (logged) ...[
            const SizedBox(height: 12),
            _card(
              title: '影视目录',
              sub: '当前：${Settings.quarkRootName}',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('扫到的视频：${CloudIndex.count} 个', style: T.bodyDim),
                  const SizedBox(height: 4),
                  Text('上次扫描：${_fmtTime(CloudIndex.scannedAt)}',
                      style: T.small),
                ],
              ),
            ),
          ],
          if (logged && CloudIndex.all.isNotEmpty) ...[
            const SizedBox(height: 12),
            _card(
              title: '扫到的资源',
              sub: '点「播放」直接看；没入库的点「入库」会顺手建一条收藏',
              child: Column(
                children: [
                  for (final e in CloudIndex.all.take(60)) _entryTile(e),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          Text(
            '说明\n'
            '· 这里用的是夸克的网页接口（逆向），只在你自己的账号里用，别分享出去。\n'
            '· 二维码两分钟就失效，失效了会自动换一张。\n'
            '· 播放走直链，直链几十分钟就过期，所以每次播放前现取。\n'
            '· 扫描会把「影视」目录（含一层子目录）里的视频按文件名解析成 标题/年份/集数，'
            '用来和收藏库里的片子对上。',
            style: T.small,
          ),
        ],
      ),
    );
  }

  static String _normTitle(String s) => s
      .replaceAll(RegExp(r'[\s·・\-_:：，,。.（）()\[\]【】、]'), '')
      .toLowerCase();

  Item? _matchItem(CloudEntry e) {
    final k = _normTitle(e.title);
    if (k.isEmpty) return null;
    for (final it in [...App.I.of(ST.movie), ...App.I.of(ST.tv)]) {
      final t = _normTitle(it.title);
      if (t.isEmpty) continue;
      if (t == k || t.contains(k) || k.contains(t)) return it;
    }
    return null;
  }

  String _sizeText(int bytes) {
    if (bytes <= 0) return '';
    final mb = bytes / 1024 / 1024;
    if (mb >= 1024) return '${(mb / 1024).toStringAsFixed(1)} GB';
    return '${mb.toStringAsFixed(0)} MB';
  }

  Widget _entryTile(CloudEntry e) {
    final matched = _matchItem(e);
    final bits = <String>[
      if (e.isTv) '剧集' else '电影',
      if (e.year != null) '${e.year}',
      if ((e.season ?? 0) > 0) '第 ${e.season} 季',
      if (e.episode != null) '第 ${e.episode} 集',
      _sizeText(e.size),
    ]..removeWhere((s) => s.isEmpty);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(e.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 13.5, fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text(
                  matched == null ? bits.join(' · ') : '${bits.join(' · ')} · 已关联「${matched.title}」',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: T.small,
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          TextButton(
            onPressed: _busy ? null : () => _playEntry(e),
            child: const Text('播放'),
          ),
          if (matched == null)
            TextButton(
              onPressed: _busy ? null : () => _importEntry(e),
              child: const Text('入库'),
            ),
        ],
      ),
    );
  }

  /// 有就复用，没有就按解析出的标题建一条（影视都走这一条）。
  Future<Item> _ensureItem(CloudEntry e) async {
    final found = _matchItem(e);
    if (found != null) return found;
    return App.I.create(
      type: e.isTv ? ST.tv : ST.movie,
      values: {
        'title': e.title,
        if (e.year != null) 'year': '${e.year}',
      },
    );
  }

  Future<void> _importEntry(CloudEntry e) async {
    setState(() => _busy = true);
    try {
      final it = await _ensureItem(e);
      if (!mounted) return;
      setState(() {});
      toast(context, '已加入收藏库：${it.title}');
    } catch (err) {
      if (!mounted) return;
      toast(context, '入库失败：$err');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _playEntry(CloudEntry e) async {
    setState(() => _busy = true);
    try {
      final it = await _ensureItem(e);
      if (!mounted) return;
      setState(() => _busy = false);
      await PlayerPage.open(context, it, entry: e);
    } catch (err) {
      if (!mounted) return;
      setState(() => _busy = false);
      toast(context, '打开失败：$err');
    }
  }

  Widget _card(
      {required String title, required String sub, required Widget child}) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: C.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: C.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text(sub, style: T.small),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }

  Future<void> _login() async {
    setState(() => _busy = true);
    try {
      final ok = await showDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (_) => const _QrLoginDialog(),
          ) ??
          false;
      if (!mounted) return;
      if (ok) {
        toast(context, '登录成功');
        await _loadIndex();
      } else {
        toast(context, '没登录成功，可以再点一次');
      }
    } catch (e) {
      if (mounted) toast(context, '登录失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadIndex() async {
    await CloudIndex.load();
    if (mounted) setState(() {});
  }

  /// 备用登录：从电脑浏览器复制 pan.quark.cn 的 Cookie 整行粘进来。
  /// 二维码有时效、扫慢了就失败，这条路不受时间限制（cookie 约 30 天）。
  Future<void> _cookieLogin() async {
    final ctl = TextEditingController(text: Settings.getString('quarkCookie'));
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: C.panel,
        title: const Text('粘贴 Cookie 登录'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '电脑上打开 pan.quark.cn 并登录 → F12 → Network → '
              '点任意一个请求 → 复制 Request Headers 里的 Cookie 整行。\n'
              '只保存在本机。',
              style: T.small,
            ),
            const SizedBox(height: 10),
            TextField(
              controller: ctl,
              maxLines: 5,
              minLines: 3,
              style: const TextStyle(fontSize: 12),
              decoration: const InputDecoration(
                hintText: '__pus=...; __puus=...; ...',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('验证并保存'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final raw = ctl.text.trim();
    if (raw.isEmpty) return;
    setState(() => _busy = true);
    try {
      await QuarkApi.setCookie(raw);
      // 用「列根目录」验证这串 cookie 真的能用
      await QuarkApi.list('0');
      await _loadIndex();
      if (mounted) toast(context, '登录成功');
    } catch (e) {
      await QuarkApi.logout();
      if (mounted) toast(context, '这串 Cookie 不能用：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickFolder() async {
    setState(() => _busy = true);
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: C.panel,
        isScrollControlled: true,
        builder: (_) => const _FolderPicker(),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _scan() async {
    setState(() => _busy = true);
    try {
      final n = await CloudIndex.scan(
        Settings.quarkRootFid,
        rootLabel: Settings.quarkRootName,
      );
      if (!mounted) return;
      toast(context, '扫到 $n 个视频');
      setState(() {});
    } catch (e) {
      if (mounted) toast(context, '扫描失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _logout() async {
    await QuarkApi.logout();
    if (mounted) setState(() {});
  }
}

/// 扫码登录弹窗：自己管 token 的刷新（夸克的二维码大约 2 分钟就过期）。
class _QrLoginDialog extends StatefulWidget {
  const _QrLoginDialog();

  @override
  State<_QrLoginDialog> createState() => _QrLoginDialogState();
}

class _QrLoginDialogState extends State<_QrLoginDialog> {
  String? _token;
  String? _url;
  String? _error;
  Timer? _poll;
  Timer? _refresh;
  int _seq = 0;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    _newQr();
  }

  @override
  void dispose() {
    _poll?.cancel();
    _refresh?.cancel();
    super.dispose();
  }

  Future<void> _newQr() async {
    if (_done) return;
    final seq = ++_seq;
    try {
      final (token, url) = await QuarkApi.qrToken();
      if (!mounted || seq != _seq) return;
      setState(() {
        _token = token;
        _url = url;
        _error = null;
      });
      _poll?.cancel();
      _poll = Timer.periodic(const Duration(seconds: 2), (_) => _pollOnce(seq));
      _refresh?.cancel();
      _refresh = Timer(const Duration(seconds: 90), _newQr);
    } catch (e) {
      if (mounted && seq == _seq) setState(() => _error = '拿二维码失败：$e');
    }
  }

  Future<void> _pollOnce(int seq) async {
    final token = _token;
    if (_done || token == null || seq != _seq) return;
    try {
      final ticket = await QuarkApi.pollTicket(token);
      if (ticket == null || !mounted || seq != _seq) return;
      _done = true;
      _poll?.cancel();
      _refresh?.cancel();
      final ok = await QuarkApi.loginWithTicket(ticket);
      if (mounted) Navigator.of(context).pop(ok);
    } catch (_) {
      // 出错就当没扫到，下个周期再试
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: C.panel,
      title: const Text('用夸克 App 扫码'),
      content: SizedBox(
        width: 250,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              color: Colors.white,
              padding: const EdgeInsets.all(10),
              child: _url == null
                  ? const SizedBox(
                      width: 200,
                      height: 200,
                      child: Center(child: CircularProgressIndicator()),
                    )
                  : QrImageView(
                      data: _url!,
                      size: 200,
                      backgroundColor: Colors.white,
                      errorCorrectionLevel: QrErrorCorrectLevel.M,
                    ),
            ),
            const SizedBox(height: 10),
            Text(
              _error ??
                  '打开夸克 App → 扫一扫 → 手机上点「确认登录」\n'
                      '（二维码过期会自动换一张）',
              style: T.small,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 6),
            TextButton(
              onPressed: _newQr,
              child: const Text('换一张'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            _done = true;
            _poll?.cancel();
            _refresh?.cancel();
            Navigator.of(context).pop(false);
          },
          child: const Text('取消'),
        ),
      ],
    );
  }
}

/// 目录选择：从根目录一层层点进去，可以「选这个目录」。
class _FolderPicker extends StatefulWidget {
  const _FolderPicker();

  @override
  State<_FolderPicker> createState() => _FolderPickerState();
}

class _FolderPickerState extends State<_FolderPicker> {
  String _fid = '0';
  String _label = '根目录';
  final List<(String, String)> _stack = [];
  List<QuarkFile> _list = const [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _open('0', '根目录');
  }

  Future<void> _open(String fid, String label) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await QuarkApi.list(fid);
      setState(() {
        _fid = fid;
        _label = label;
        _list = list.where((e) => e.isDir).toList();
        _loading = false;
      });
    } catch (e) {
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('当前：$_label',
                      style: const TextStyle(
                          fontSize: 15, fontWeight: FontWeight.w600)),
                ),
                if (_stack.isNotEmpty)
                  TextButton(
                    onPressed: () {
                      final (fid, label) = _stack.removeLast();
                      _open(fid, label);
                    },
                    child: const Text('上一级'),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            if (_loading) const LinearProgressIndicator(minHeight: 2),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(_error!, style: T.small),
              ),
            ConstrainedBox(
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(context).size.height * 0.5),
              child: ListView(
                shrinkWrap: true,
                children: _list
                    .map((f) => ListTile(
                          dense: true,
                          leading: const Icon(Icons.folder_outlined, size: 20),
                          title: Text(f.name,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          onTap: () {
                            _stack.add((_fid, _label));
                            _open(f.fid, f.name);
                          },
                        ))
                    .toList(),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: () async {
                  await Settings.setString('quarkRootFid', _fid);
                  await Settings.setString('quarkRootName', _label);
                  if (context.mounted) Navigator.of(context).pop();
                },
                child: Text('选这个目录：$_label'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
