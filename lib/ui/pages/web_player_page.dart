import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../data/quark.dart';
import '../theme.dart';

/// 方案 A：让夸克自己的网页播放器来播。
///
/// 我们的播放器拿不到可播的流时（体积上限 23018、转码 14001、HLS 打不开…），
/// 把登录态注入 WebView 直接跳夸克网页版，由它自己的签名流程去取流 —— 一定能播。
/// 代价：功能由夸克决定（倍速/拖动/全屏/清晰度有；外挂字幕/画中画/进度回写没有）。
class WebPlayerPage extends StatefulWidget {
  const WebPlayerPage({super.key, required this.title, this.fid});

  final String title;

  /// 要打开的文件 id；为空就落到网盘首页，让用户自己点。
  final String? fid;

  @override
  State<WebPlayerPage> createState() => _WebPlayerPageState();
}

class _WebPlayerPageState extends State<WebPlayerPage> {
  late final WebViewController _c;
  bool _loading = true;

  String get _url {
    final f = widget.fid;
    if (f == null || f.isEmpty) return 'https://pan.quark.cn/list';
    // 夸克网页版是 SPA，这一条会直接定位到该文件所在的列表
    return 'https://pan.quark.cn/list#/list/all/$f';
  }

  @override
  void initState() {
    super.initState();
    _c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setNavigationDelegate(NavigationDelegate(
        onPageStarted: (_) {
          if (mounted) setState(() => _loading = true);
        },
        onPageFinished: (_) {
          if (mounted) setState(() => _loading = false);
          final raw = QuarkApi.cookie;
          if (raw.isNotEmpty) _c.runJavaScript(_cookieJs(raw));
        },
      ));
    _boot();
  }

  Future<void> _boot() async {
    final raw = QuarkApi.cookie;
    try {
      await _c.loadRequest(
        Uri.parse(_url),
        headers: raw.isEmpty ? const {} : {'Cookie': raw},
      );
    } catch (_) {
      await _c.loadRequest(Uri.parse(_url));
    }
    if (raw.isNotEmpty) {
      // loadRequest 的 headers 只作用于文档本身；页面里发的 XHR 要另种一遍 cookie
      await _c.runJavaScript(_cookieJs(raw));
    }
  }

  String _cookieJs(String raw) {
    final sb = StringBuffer();
    for (final part in raw.split(';')) {
      final i = part.indexOf('=');
      if (i <= 0) continue;
      final name = part.substring(0, i).trim();
      final value = part.substring(i + 1).trim();
      if (name.isEmpty) continue;
      sb.writeln("document.cookie='$name=$value; path=/; domain=.quark.cn';");
    }
    return sb.toString();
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
            tooltip: '重新载入',
            onPressed: _boot,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: Stack(
              children: [
                WebViewWidget(controller: _c),
                if (_loading)
                  const Center(child: CircularProgressIndicator()),
              ],
            ),
          ),
          Container(
            color: Colors.black87,
            padding: EdgeInsets.only(
              left: 12,
              right: 12,
              top: 8,
              bottom: 8 + MediaQuery.of(context).padding.bottom,
            ),
            child: Row(
              children: [
                const Expanded(
                  child: Text(
                    '这是夸克网页版播放器：能倍速、拖动、全屏，字幕和进度记录由夸克管。',
                    style: TextStyle(color: Colors.white54, fontSize: 11),
                  ),
                ),
                TextButton(
                  onPressed: () async {
                    await _c.loadRequest(
                      Uri.parse('https://pan.quark.cn/list'),
                      headers: {'Cookie': QuarkApi.cookie},
                    );
                  },
                  child: const Text('网盘首页'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
