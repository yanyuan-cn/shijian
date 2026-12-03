import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart';

import 'settings.dart';

/// 夸克网盘最小可用客户端（逆向接口，仅个人自用）。
///
/// 只做四件事：扫码登录拿 cookie、列目录、取播放直链、判断登录是否还有效。
class QuarkApi {
  QuarkApi();

  static const _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0 Safari/537.36';

  static String get _cookie => Settings.getString('quarkCookie') ?? '';
  static bool get loggedIn => _cookie.isNotEmpty;

  static Future<void> setCookie(String c) => Settings.setString('quarkCookie', c);
  static Future<void> logout() => Settings.remove('quarkCookie');

  static Dio _dio({bool withCookie = true}) {
    final d = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 20),
      headers: {
        'User-Agent': _ua,
        'Referer': 'https://pan.quark.cn/',
        if (withCookie) 'Cookie': _cookie,
      },
    ));
    return d;
  }

  static String _rid() {
    final r = Random();
    const hex = '0123456789abcdef';
    return List.generate(32, (_) => hex[r.nextInt(16)]).join();
  }

  // ---------------- 扫码登录 ----------------

  /// 夸克那两个接口都要带这三个反爬参数，否则 token 一签发就被当成过期。
  static Map<String, dynamic> _anti() {
    final now = DateTime.now().millisecondsSinceEpoch;
    return {'request_id': _rid(), '__dt': '$now', '__t': '$now'};
  }

  /// ① 申请一个二维码 token；返回 (token, 二维码内容 url)。
  /// 注意：token 有效期很短（约 2 分钟），超时要重新申请。
  static Future<(String, String)> qrToken() async {
    final r = await _dio(withCookie: false).get(
      'https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin',
      queryParameters: {'client_id': '532', 'v': '1.2', ..._anti()},
    );
    final token = r.data['data']['members']['token'] as String;
    final url = 'https://su.quark.cn/4_eMHBJ?token=$token&client_id=532&ssb=weblogin';
    return (token, url);
  }

  /// ② 轮询扫码结果；返回 ticket（已确认）或 null（还没扫）。
  static Future<String?> pollTicket(String token) async {
    final r = await _dio(withCookie: false).get(
      'https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken',
      queryParameters: {
        'client_id': '532',
        'v': '1.2',
        'token': token,
        ..._anti(),
      },
    );
    final data = r.data;
    if (data is Map && data['status'] == 2000000) {
      return data['data']['members']['service_ticket'] as String?;
    }
    return null;
  }

  /// 二维码是否已经失效（需要重新申请）。夸克返回的 status 里 50004xxx 一带是失效。
  static Future<bool> qrExpired(String token) async {
    try {
      final r = await _dio(withCookie: false).get(
        'https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken',
        queryParameters: {
          'client_id': '532',
          'v': '1.2',
          'token': token,
          ..._anti(),
        },
      );
      final data = r.data;
      if (data is! Map) return true;
      final st = data['status'];
      if (st == 2000000) return false;
      final msg = '${data['message'] ?? ''}';
      return st != 0 && (msg.contains('过期') || msg.contains('失效') || st != null);
    } catch (_) {
      return true;
    }
  }

  /// ③ 用 ticket 换 cookie 并保存。
  static Future<bool> loginWithTicket(String ticket) => _finishLogin(ticket);

  static Future<bool> _finishLogin(String ticket) async {
    // 再请求一次，手动收集 set-cookie。
    final r = await Dio(BaseOptions(
      headers: {'User-Agent': _ua},
      validateStatus: (s) => true,
      followRedirects: false,
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 15),
    )).get(
      'https://pan.quark.cn/account/info',
      queryParameters: {'st': ticket, 'lw': 'scan'},
    );
    final cookies = <String>[];
    final setList = r.headers.map['set-cookie'];
    if (setList != null) {
      for (final c in setList) {
        final kv = c.split(';').first.trim();
        if (kv.contains('=')) cookies.add(kv);
      }
    }
    if (cookies.isEmpty) return false;
    await setCookie(cookies.join('; '));
    return true;
  }

  // ---------------- 目录 / 直链 ----------------

  /// 列出目录内容（根目录用 "0"）。
  static Future<List<QuarkFile>> list(String fid) async {
    final r = await _dio().get(
      'https://drive-pc.quark.cn/1/clouddrive/file/sort',
      queryParameters: {
        'pr': 'ucpro',
        'fr': 'pc',
        'uc_param_str': '',
        'pdir_fid': fid.isEmpty ? '0' : fid,
        '_page': 1,
        '_size': 200,
        '_fetch_total': 1,
        '_sort': 'file_type:asc,file_name:asc',
      },
      options: Options(validateStatus: (s) => true),
    );
    final data = r.data;
    if (data is! Map) throw QuarkError('返回格式不对');
    final list = (data['data']?['list'] as List?) ?? const [];
    return list.map((e) => QuarkFile(
          fid: '${e['fid']}',
          name: '${e['file_name']}',
          isDir: e['file_type'] == 0,
          size: (e['size'] as num?)?.toInt() ?? 0,
        )).toList();
  }

  /// 取播放直链（有效期很短，播放前现取）。
  /// 失败时抛 [QuarkError]，message 里带服务端给的原因，方便界面直接显示。
  static Future<String> fetchPlaybackUrl(String fid) async {
    Object? lastErr;
    for (final host in const ['drive-pc.quark.cn', 'drive.quark.cn']) {
      try {
        final r = await _dio().post(
          'https://$host/1/clouddrive/file/download',
          queryParameters: {'pr': 'ucpro', 'fr': 'pc', 'uc_param_str': ''},
          data: {'fids': [fid]},
          options: Options(
            contentType: Headers.jsonContentType,
            validateStatus: (s) => true,
          ),
        );
        final data = r.data;
        if (data is! Map) {
          lastErr = '返回格式不对（HTTP ${r.statusCode}）';
          continue;
        }
        final code = data['code'];
        final msg = '${data['message'] ?? ''}'.trim();
        final list = (data['data'] as List?) ?? const [];
        if (list.isNotEmpty) {
          final u = '${list.first['download_url'] ?? ''}'.trim();
          if (u.isNotEmpty && u != 'null') return u;
        }
        // 走到这里说明服务端没给 URL，把它的原话带出去
        lastErr = msg.isNotEmpty
            ? msg
            : (code == 0 ? '服务端没返回下载地址（可能没有直链额度）' : 'code=$code');
      } catch (e) {
        lastErr = '$e';
      }
    }
    throw QuarkError('$lastErr');
  }

  /// 兼容旧调用：失败返回 null。
  static Future<String?> playbackUrl(String fid) async {
    try {
      return await fetchPlaybackUrl(fid);
    } catch (_) {
      return null;
    }
  }
}

class QuarkFile {
  const QuarkFile({
    required this.fid,
    required this.name,
    required this.isDir,
    required this.size,
  });

  final String fid;
  final String name;
  final bool isDir;
  final int size;
}

class QuarkError implements Exception {
  QuarkError(this.message);
  final String message;

  @override
  String toString() => message;
}
