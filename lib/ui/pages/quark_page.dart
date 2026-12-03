import 'dart:async';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../data/cloud_index.dart';
import '../../data/quark.dart';
import '../../data/settings.dart';
import '../kit.dart';
import '../theme.dart';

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
                if (!logged)
                  FilledButton(
                    onPressed: _busy ? null : _login,
                    child: const Text('扫码登录'),
                  )
                else ...[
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
                  Text('扫到的视频：${CloudIndex.count} 个',
                      style: T.bodyDim),
                  const SizedBox(height: 4),
                  Text('上次扫描：${_fmtTime(CloudIndex.scannedAt)}',
                      style: T.small),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          Text(
            '说明\n'
            '· 这里用的是夸克的网页接口（逆向），只在你自己的账号里用，别分享出去。\n'
            '· 播放走直链，直链几十分钟就过期，所以每次播放前现取。\n'
            '· 扫描会把「影视」目录（含一层子目录）里的视频按文件名解析成 标题/年份/集数，'
            '用来和收藏库里的片子对上。',
            style: T.small,
          ),
        ],
      ),
    );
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
    String? token;
    try {
      final (t, url) = await QuarkApi.qrToken();
      token = t;
      if (!mounted) return;
      var done = false;
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setD) {
            // 每 2 秒问一次扫没扫
            Timer.periodic(const Duration(seconds: 2), (timer) async {
              if (done) {
                timer.cancel();
                return;
              }
              try {
                final ticket = await QuarkApi.pollTicket(t);
                if (ticket == null) return;
                final ok = await QuarkApi.loginWithTicket(ticket);
                done = true;
                timer.cancel();
                if (ctx.mounted) Navigator.of(ctx).pop();
                if (!mounted) return;
                setState(() => _busy = false);
                toast(context, ok ? '登录成功' : '登录失败，换一次再试');
                if (ok) await _loadIndex();
              } catch (_) {}
            });
            return AlertDialog(
              backgroundColor: C.panel,
              title: const Text('用夸克 App 扫码'),
              content: SizedBox(
                width: 240,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      color: Colors.white,
                      padding: const EdgeInsets.all(10),
                      child: QrImageView(
                        data: url,
                        size: 200,
                        backgroundColor: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text('打开夸克 App → 扫一扫，扫完这里会自动关',
                        style: T.small, textAlign: TextAlign.center),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    done = true;
                    Navigator.of(ctx).pop();
                  },
                  child: const Text('取消'),
                ),
              ],
            );
          },
        ),
      );
    } catch (e) {
      if (mounted) toast(context, '拿二维码失败：$e');
    } finally {
      if (mounted && _busy) setState(() => _busy = false);
      token = null;
    }
  }

  Future<void> _loadIndex() async {
    await CloudIndex.load();
    if (mounted) setState(() {});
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
