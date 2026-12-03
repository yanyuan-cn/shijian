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
  /// 给 WebView 注入登录态用
  static String get cookie => _cookie;
  static bool get loggedIn => _cookie.isNotEmpty;

  static Future<void> setCookie(String c) => Settings.setString('quarkCookie', c);
  static Future<void> logout() => Settings.remove('quarkCookie');

  /// 播放器要用的请求头：夸克的转码流是防盗链的，
  /// 只带 Referer/UA 往往还是 403，必须把 Cookie 一起带上。
  static Map<String, String> get playHeaders => {
        'Referer': 'https://pan.quark.cn/',
        'Origin': 'https://pan.quark.cn',
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
            'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 '
            'Safari/537.36',
        if (_cookie.isNotEmpty) 'Cookie': _cookie,
      };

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
  ///
  /// 顺序：
  /// 1. 官方直链 `file/download` —— 免费账号对**单文件体积**有上限，
  ///    超了会返回 `download file size limit[...]`，这时候往下走；
  /// 2. 网页播放器的转码接口 `file/play` —— 返回 m3u8，不占直链额度，
  ///    体积不受限（画质会被压）。
  ///
  /// 全都失败时抛 [QuarkError]，带上最有信息量的那条服务端原话。
  static Future<String> fetchPlaybackUrl(String fid) async {
    final diag = <String>[];
    String? directErr;
    try {
      final u = await _directUrl(fid, diag);
      if (u.isNotEmpty) return u;
    } on QuarkError catch (e) {
      directErr = e.message;
    } catch (e) {
      directErr = '$e';
    }
    // 直链拿不到（多半是超体积限制）→ 试转码播放
    final hls = await _playUrl(fid, diag);
    if (hls != null && hls.isNotEmpty) return hls;
    final msg = directErr ?? '取不到播放地址：这台设备上没有可用的播放方式';
    if (msg.toLowerCase().contains('size limit') ||
        msg.contains('体积') ||
        msg.contains('size')) {
      throw QuarkError(
          '$msg\n\n这是夸克账号的「单文件体积上限」，转码通道也没能取到地址。\n'
          '· 账号显示 SVIP 仍报错 → Cookie 可能被识别成访客，重新从 Chrome 复制整行 Cookie\n'
          '· 没有 SVIP → 开会员，或换个体积更小的片源版本',
          detail: diag.join('\n'));
    }
    throw QuarkError(msg, detail: diag.join('\n'));
  }

  /// 直链
  static Future<String> _directUrl(String fid, List<String> diag) async {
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
          diag.add('直链 $host → HTTP ${r.statusCode} 非 JSON');
          continue;
        }
        final code = data['code'];
        final msg = '${data['message'] ?? ''}'.trim();
        final list = (data['data'] as List?) ?? const [];
        if (list.isNotEmpty) {
          final u = '${list.first['download_url'] ?? ''}'.trim();
          if (u.isNotEmpty && u != 'null') return u;
        }
        lastErr = msg.isNotEmpty
            ? msg
            : (code == 0 ? '服务端没返回下载地址（可能没有直链额度）' : 'code=$code');
        diag.add('直链 $host → HTTP ${r.statusCode} code=$code msg=$msg');
      } catch (e) {
        lastErr = '$e';
        diag.add('直链 $host → 异常 $e');
      }
    }
    throw QuarkError('$lastErr');
  }

  /// 转码播放（m3u8）。夸克网页播放器走的就是这套，不吃直链的体积额度。
  ///
  /// 实测（v1.21.0 的诊断记录）：`/1/clouddrive/file/play` 存在，
  /// 但不带 `resolution` 会返回 `HTTP 400 code=14001 Bad Parameter: [resolution is empty!]`，
  /// 所以这里按常见取值逐个试，第一个拿到地址的就用。
  /// `/1/clouddrive/file/transcode` 是 404（不存在），已去掉。
  static const List<String> _resolutions = [
    'auto',
    'origin',
    '2160p',
    '1080p',
    '720p',
    '480p',
    '360p',
    '4k',
    'fhd',
    'hd',
    'sd',
    '0',
    '1',
    '2',
    '3',
  ];

  static Future<String?> _playUrl(String fid, List<String> diag) async {
    for (final host in const ['drive-pc.quark.cn', 'drive.quark.cn']) {
      for (final res in _resolutions) {
        try {
          final r = await _dio().get(
            'https://$host/1/clouddrive/file/play',
            queryParameters: {
              'pr': 'ucpro',
              'fr': 'pc',
              'fid': fid,
              'resolution': res,
              'uc_param_str': '',
            },
            options: Options(validateStatus: (s) => true),
          );
          final data = r.data;
          if (data is! Map) continue;
          final url = _pickPlayUrl(data['data']);
          if (url != null) {
            diag.add('转码 resolution=$res -> 成功');
            return url;
          }
          // 只记录前两次失败，避免诊断区太长
          if (diag.where((s) => s.startsWith('转码')).length < 2) {
            final code = data['code'];
            final msg = '${data['message'] ?? ''}'.trim();
            diag.add('转码 resolution=$res -> HTTP ${r.statusCode} '
                'code=$code msg=$msg');
          }
        } catch (_) {
          // 换下一个取值
        }
      }
    }
    return null;
  }

  /// 从 `file/play` 的返回里挑一个可播地址，容错多种字段形态。
  static String? _pickPlayUrl(Object? d) {
    if (d is! Map) return null;
    String? clean(Object? v) {
      final s = '${v ?? ''}'.trim();
      return s.startsWith('http') ? s : null;
    }

    final vl = d['video_list'];
    if (vl is List) {
      for (final item in vl) {
        if (item is! Map) continue;
        for (final k in const ['play_url', 'url', 'm3u8_url']) {
          final u = clean(item[k]);
          if (u != null) return u;
        }
        final vi = item['video_info'];
        if (vi is Map) {
          for (final k in const ['play_url', 'url']) {
            final u = clean(vi[k]);
            if (u != null) return u;
          }
        }
      }
    }
    final vi = d['video_info'];
    if (vi is Map) {
      for (final k in const ['play_url', 'url']) {
        final u = clean(vi[k]);
        if (u != null) return u;
      }
    }
    for (final k in const [
      'play_url',
      'url',
      'm3u8',
      'hls_url',
      'video_url',
      'transcode_url',
    ]) {
      final u = clean(d[k]);
      if (u != null) return u;
    }
    return null;
  }

  /// 账号身份：SVIP / 普通。用来判断「单文件体积限制」会不会挡到播放。
  /// 取不到（接口变了/没登录）就返回 null，不影响播放流程。
  static Future<String?> memberLabel() async {
    for (final host in const ['drive-pc.quark.cn', 'drive.quark.cn']) {
      for (final path in const [
        '/1/clouddrive/member',
        '/1/clouddrive/config',
        '/1/clouddrive/privilege',
      ]) {
        try {
          final r = await _dio().get(
            'https://$host$path',
            queryParameters: {'pr': 'ucpro', 'fr': 'pc', 'uc_param_str': ''},
            options: Options(validateStatus: (s) => true),
          );
          final data = r.data;
          if (data is! Map) continue;
          final d = data['data'];
          String? raw;
          if (d is Map) {
            for (final k in const [
              'member_type',
              'member_name',
              'vip_type',
              'member_title',
              'level_name',
            ]) {
              final v = '${d[k] ?? ''}'.trim();
              if (v.isNotEmpty && v != 'null') {
                raw = v;
                break;
              }
            }
            // 有的返回是 { member: {...} } / { vip_info: {...} }
            if (raw == null) {
              for (final k in const ['member', 'vip_info', 'user']) {
                final sub = d[k];
                if (sub is Map) {
                  for (final kk in const ['type', 'name', 'title', 'level']) {
                    final v = '${sub[kk] ?? ''}'.trim();
                    if (v.isNotEmpty && v != 'null') {
                      raw = v;
                      break;
                    }
                  }
                }
                if (raw != null) break;
              }
            }
          }
          if (raw == null) continue;
          final up = raw.toUpperCase();
          if (up.contains('SVIP') ||
              up.contains('SUPER') ||
              up.contains('88')) {
            return 'SVIP（可以放原画，直链优先）';
          }
          if (up.contains('VIP')) return 'VIP（大文件可能仍受限，会自动走转码）';
          return '普通账号（单文件受体积限制，会自动走转码）';
        } catch (_) {
          // 换下一个
        }
      }
    }
    return null;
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
  QuarkError(this.message, {this.detail});
  final String message;

  /// 逐条尝试记录（接口/HTTP 码/服务端 code 与 message），
  /// 出问题时直接显示出来，省得来回猜。
  final String? detail;

  @override
  String toString() => message;
}
