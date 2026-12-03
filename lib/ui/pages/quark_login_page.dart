import 'dart:async';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../theme.dart';

/// 夸克登录：直接开夸克自己的网页版，用户在里面扫码或账号密码登录。
///
/// 思路跟 Ghosten Player 一样——不逆向它家的登录接口，就让页面自己完成登录，
/// 我们只在旁边守着，等 Cookie 里出现 `__puus` 就收工。
/// 返回值为整行 Cookie（`a=1; b=2` 形式），失败返回 null。
class QuarkLoginPage extends StatefulWidget {
  const QuarkLoginPage({super.key});

  @override
  State<QuarkLoginPage> createState() => _QuarkLoginPageState();
}

class _QuarkLoginPageState extends State<QuarkLoginPage> {
  late final WebViewController _c;
  Timer? _ticker;
  bool _done = false;
  String _hint = '在下面登录夸克（扫码或账号密码都行），登录成功会自动返回';

  @override
  void initState() {
    super.initState();
    _c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent(
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36')
      ..loadRequest(Uri.parse('https://pan.quark.cn/'));
    _ticker = Timer.periodic(const Duration(milliseconds: 1200), (_) => _probe());
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  Future<void> _probe() async {
    if (_done) return;
    try {
      final raw = await _c.runJavaScriptReturningResult('document.cookie');
      final cookie = _clean(raw);
      if (_hasPus(cookie)) {
        _done = true;
        _ticker?.cancel();
        if (mounted) Navigator.of(context).pop(cookie);
      }
    } catch (_) {
      // 页面还没加载完，下一次再试
    }
  }

  /// 手动确认：不管探没探到，都读一次 Cookie 交出去（给 HttpOnly 探不到的情况兜底）。
  Future<void> _manual() async {
    try {
      final raw = await _c.runJavaScriptReturningResult('document.cookie');
      final cookie = _clean(raw);
      if (!_hasPus(cookie)) {
        setState(() => _hint = '还没登录成功：没读到 __puus。请先完成登录，或改用「粘贴 Cookie」。');
        return;
      }
      _done = true;
      if (mounted) Navigator.of(context).pop(cookie);
    } catch (e) {
      setState(() => _hint = '读取 Cookie 失败：$e');
    }
  }

  static String _clean(Object? raw) {
    var s = '$raw'.trim();
    if (s.startsWith('"') && s.endsWith('"') && s.length > 1) {
      s = s.substring(1, s.length - 1);
    }
    return s;
  }

  static bool _hasPus(String cookie) {
    return cookie.split(';').map((e) => e.split('=').first.trim()).contains('__puus');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: C.bg,
      appBar: AppBar(
        backgroundColor: C.bar,
        elevation: 0,
        title: const Text('登录夸克', style: TextStyle(fontSize: 15)),
        actions: [
          TextButton(
            onPressed: _manual,
            child: Text('我已登录', style: TextStyle(color: C.accent, fontSize: 13)),
          ),
        ],
      ),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            color: C.panel,
            child: Text(_hint,
                style: const TextStyle(color: C.text3, fontSize: 11.5, height: 1.5)),
          ),
          Expanded(
            child: WebViewWidget(controller: _c),
          ),
        ],
      ),
    );
  }
}
