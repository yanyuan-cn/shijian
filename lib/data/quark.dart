import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart';

import 'settings.dart';

/// 夸克网盘客户端（网页版逆向接口，仅个人自用）。
///
/// 播放地址的取法照抄开源项目 QuarkBox（hongyanmo/QuarkBox）的 QuarkClient：
///   1. 转码通道 `POST /file/v2/play`（要一次把全部清晰度都问一遍，拿回来一个列表）；
///   2. 原画直链 `POST /file/download` —— **必须用 PC 客户端 UA**，
///      用浏览器的 UA 会被当成普通账号，大文件直接返回 code 23018
///      `download file size limit`（之前一直播不了就是栽在这）。
class QuarkApi {
  QuarkApi();

  /// 网页端 UA（列目录、会员信息用）
  static const _webUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  /// PC 客户端 UA（取原画直链用，见类注释）
  static const _pcUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) quark-cloud-drive/3.12.1 Chrome/112.0.5615.165 '
      'Electron/24.1.3.8 Safari/537.36 Channel/pckk_other_ch';

  static const _pcApi = 'https://drive-pc.quark.cn/1/clouddrive';
  static const _panApi = 'https://pan.quark.cn';

  static String get _cookie => Settings.getString('quarkCookie') ?? '';

  /// 给 WebView 注入登录态用
  static String get cookie => _cookie;
  static bool get loggedIn => _cookie.isNotEmpty;

  static Future<void> setCookie(String c) => Settings.setString('quarkCookie', c);
  static Future<void> logout() => Settings.remove('quarkCookie');

  /// 登录态是否真的在（和 QuarkBox 的 hasCookie 一致）。
  static bool get hasCookie =>
      _cookie.contains('__puus=') || _cookie.contains('__pus=');

  /// 播放器要用的默认请求头（没有指定清晰度时用）。
  static Map<String, String> get playHeaders => headersFor();

  /// 按某个清晰度变体生成播放请求头：原画必须带 PC UA。
  static Map<String, String> headersFor({String? userAgent, String? referer}) => {
        'User-Agent': userAgent ?? _webUa,
        'Referer': referer ?? 'https://pan.quark.cn/',
        'Origin': 'https://pan.quark.cn',
        if (_cookie.isNotEmpty) 'Cookie': _cookie,
      };

  static Dio _dio({bool withCookie = true, String ua = _webUa}) => Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 20),
          headers: {
            'Accept': 'application/json, text/plain, */*',
            'Accept-Language': 'zh-CN,zh;q=0.9',
            'Referer': 'https://pan.quark.cn/',
            'Origin': 'https://pan.quark.cn',
            'User-Agent': ua,
            if (withCookie && _cookie.isNotEmpty) 'Cookie': _cookie,
          },
        ),
      );

  static String _rid() {
    final r = Random();
    const hex = '0123456789abcdef';
    return List.generate(32, (_) => hex[r.nextInt(16)]).join();
  }

  // ---------------- 扫码登录（保留旧参数，供备用） ----------------

  static Map<String, dynamic> _anti() {
    final now = DateTime.now().millisecondsSinceEpoch;
    return {'request_id': _rid(), '__dt': '$now', '__t': '$now'};
  }

  // ---------------- 通用请求 ----------------

  static const Map<String, dynamic> _baseQuery = {
    'pr': 'ucpro',
    'fr': 'pc',
    'uc_param_str': '',
  };

  static bool _isAuthError(Object? code) {
    final c = int.tryParse('$code') ?? 0;
    return c == 401 || c == 31001 || c == 20002 || c == 31023;
  }

  static String _unescapeHtml(String s) => s
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'");

  /// 发请求并把「业务失败」变成 [QuarkError]，消息尽量用服务端原话。
  static Future<Map<String, dynamic>> _json(
    String url, {
    String method = 'GET',
    Map<String, dynamic>? query,
    Map<String, dynamic>? body,
    String ua = _webUa,
    List<String>? diag,
  }) async {
    final qp = <String, dynamic>{..._baseQuery, ...?query};
    try {
      final r = await _dio(ua: ua).request<dynamic>(
        url,
        queryParameters: qp,
        data: body == null ? null : jsonEncode(body),
        options: Options(
          method: method,
          contentType: Headers.jsonContentType,
          validateStatus: (s) => true,
        ),
      );
      final data = r.data;
      if (data is! Map) {
        diag?.add('$method $url → HTTP ${r.statusCode} 非 JSON');
        throw QuarkError('夸克接口返回异常（HTTP ${r.statusCode}）');
      }
      final code = data['code'];
      final msg = _unescapeHtml(
          '${data['message'] ?? data['msg'] ?? ''}'.trim());
      if (r.statusCode == 401 || _isAuthError(code)) {
        diag?.add('$method $url → HTTP ${r.statusCode} code=$code msg=$msg');
        throw QuarkError(msg.isNotEmpty ? msg : '登录已失效，请重新登录夸克网盘');
      }
      final hasCode = data.containsKey('code') &&
          data['code'] != null &&
          '${data['code']}'.isNotEmpty;
      final successFalse = data['success'] == false;
      if ((r.statusCode ?? 0) >= 400 ||
          successFalse ||
          (hasCode && '${data['code']}'.trim() != '0')) {
        diag?.add('$method $url → HTTP ${r.statusCode} code=$code msg=$msg');
        throw QuarkError(
            msg.isNotEmpty ? msg : '接口错误 $code（HTTP ${r.statusCode}）');
      }
      return Map<String, dynamic>.from(data);
    } on QuarkError {
      rethrow;
    } catch (e) {
      diag?.add('$method $url → 异常 $e');
      throw QuarkError('网络请求失败：$e');
    }
  }

  // ---------------- 目录 ----------------

  /// 列出目录内容（根目录用 "0"），翻页拿全。
  static Future<List<QuarkFile>> list(String fid) async {
    final out = <QuarkFile>[];
    for (var page = 1; page <= 200; page++) {
      final json = await _json(
        '$_pcApi/file/sort',
        query: {
          ..._baseQuery,
          'pdir_fid': fid.isEmpty ? '0' : fid,
          '_page': page,
          '_size': 100,
          '_fetch_total': 1,
          '_fetch_sub_dirs': 0,
          '_sort': 'file_type:asc,file_name:asc',
          'fetch_all_file': 1,
          'fetch_risk_file_name': 1,
        },
      );
      final data = json['data'];
      final list = (data is Map ? data['list'] as List? : null) ?? const [];
      if (list.isEmpty) break;
      for (final e in list) {
        if (e is! Map) continue;
        out.add(QuarkFile(
          fid: '${e['fid']}',
          name: '${e['file_name']}',
          isDir: e['file_type'] == 0,
          size: (e['size'] as num?)?.toInt() ?? 0,
        ));
      }
      if (list.length < 100) break;
    }
    return out;
  }

  // ---------------- 播放地址 ----------------

  static final Map<String, ({int at, QuarkStream stream})> _streamCache = {};
  static const _streamTtlMs = 6 * 60 * 1000;

  /// 取播放流：转码变体 + 原画直链，按清晰度排好序。
  ///
  /// [prefer]：'' / 'auto' 自动挑最高；'original' 优先原画；其它按实际 resolution 名。
  static Future<QuarkStream> playStream(String fid,
      {String prefer = 'auto', bool force = false}) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final cacheKey = '$fid|$prefer';
    final hit = _streamCache[cacheKey];
    if (!force && hit != null && now - hit.at < _streamTtlMs) {
      return hit.stream;
    }
    final diag = <String>[];
    final variants = <QuarkVariant>[];
    var defaultRes = '';

    // 1) 转码通道：一次问全部清晰度
    try {
      final json = await _json(
        '$_pcApi/file/v2/play',
        method: 'POST',
        body: {
          'fid': fid,
          'resolutions': 'low,normal,high,super,2k,4k',
          'supports': 'fmp4,m3u8',
        },
        diag: diag,
      );
      final d = json['data'];
      if (d is Map) {
        defaultRes = '${d['default_resolution'] ?? ''}';
        final vl = d['video_list'];
        if (vl is List) {
          for (final v in vl) {
            if (v is! Map) continue;
            final vi = v['video_info'];
            if (vi is! Map) continue;
            final url = '${vi['url'] ?? ''}'.trim();
            if (url.isEmpty || url == 'null') continue;
            final audio = vi['audio'];
            variants.add(QuarkVariant(
              resolution: '${v['resolution'] ?? vi['resolution'] ?? ''}'
                  .trim()
                  .isEmpty
                  ? 'auto'
                  : '${v['resolution'] ?? vi['resolution']}'.trim(),
              url: url,
              format: '${vi['format'] ?? ''}'.trim(),
              width: (vi['width'] as num?)?.toInt() ?? 0,
              height: (vi['height'] as num?)?.toInt() ?? 0,
              size: (vi['size'] as num?)?.toInt() ?? 0,
              bitrate: (vi['bitrate'] as num?)?.toInt() ?? 0,
              codec: '${vi['codec'] ?? ''}'.trim(),
              audioCodec: audio is Map ? '${audio['codec'] ?? ''}' : '',
              userAgent: _webUa,
              referer: 'https://pan.quark.cn/',
            ));
          }
        }
      }
    } catch (e) {
      diag.add('转码 v2/play 失败：${e is QuarkError ? e.message : e}');
    }

    // 2) 原画直链：必须 PC 客户端 UA
    try {
      final u = await _downloadUrl(fid, diag: diag);
      if (u.isNotEmpty) {
        variants.add(QuarkVariant(
          resolution: 'original',
          url: u,
          format: 'direct',
          userAgent: _pcUa,
          referer: 'https://pan.quark.cn/',
        ));
      }
    } catch (e) {
      diag.add('直链 file/download 失败：${e is QuarkError ? e.message : e}');
    }

    if (variants.isEmpty) {
      throw QuarkError(
        '取不到播放地址（转码通道和原画直链都失败）',
        detail: diag.join('\n'),
      );
    }

    const rank = {
      'original': 8,
      'raw': 8,
      '4k': 7,
      '2k': 6,
      'super': 5,
      'high': 4,
      'normal': 3,
      'low': 2,
    };
    variants.sort((a, b) =>
        (rank[b.resolution.toLowerCase()] ?? 0)
            .compareTo(rank[a.resolution.toLowerCase()] ?? 0));

    QuarkVariant picked;
    final p = prefer.trim().toLowerCase();
    if (p.isEmpty || p == 'auto') {
      picked = variants.firstWhere(
        (v) => v.resolution.toLowerCase() == '4k',
        orElse: () => variants.firstWhere(
          (v) => v.resolution.toLowerCase() == '2k',
          orElse: () => variants.firstWhere(
            (v) => v.resolution.toLowerCase() == 'super',
            orElse: () => variants.firstWhere(
              (v) => v.resolution.toLowerCase() != 'original',
              orElse: () => variants.first,
            ),
          ),
        ),
      );
    } else {
      picked = variants.firstWhere(
        (v) => v.resolution.toLowerCase() == p,
        orElse: () => variants.first,
      );
    }

    final stream = QuarkStream(
      fid: fid,
      variants: variants,
      defaultResolution: defaultRes,
      picked: picked,
    );
    _streamCache[cacheKey] = (at: now, stream: stream);
    return stream;
  }

  /// 取原画直链（PC 客户端 UA）。
  static Future<String> _downloadUrl(String fid, {List<String>? diag}) async {
    for (final host in const ['drive-pc.quark.cn', 'drive.quark.cn']) {
      try {
        final json = await _json(
          'https://$host/1/clouddrive/file/download',
          method: 'POST',
          query: _baseQuery,
          body: {
            'fids': [fid],
          },
          ua: _pcUa,
          diag: diag,
        );
        final arr = json['data'];
        if (arr is List && arr.isNotEmpty && arr.first is Map) {
          final u = '${(arr.first as Map)['download_url'] ?? ''}'.trim();
          if (u.isNotEmpty && u != 'null') return u;
        }
        diag?.add('直链 $host → 没返回 download_url');
      } catch (e) {
        diag?.add('直链 $host → ${e is QuarkError ? e.message : e}');
      }
    }
    throw QuarkError('没取到原画直链');
  }

  /// 兼容旧调用：返回当前清晰度最高的可播地址。
  static Future<String> fetchPlaybackUrl(String fid,
      {String prefer = 'auto'}) async {
    final s = await playStream(fid, prefer: prefer);
    return s.picked.url;
  }

  /// 兼容旧调用：失败返回 null。
  static Future<String?> playbackUrl(String fid) async {
    try {
      return await fetchPlaybackUrl(fid);
    } catch (_) {
      return null;
    }
  }

  /// 账号身份：SVIP / 普通。
  static Future<String?> memberLabel() async {
    for (final host in const ['drive-pc.quark.cn', 'drive.quark.cn']) {
      for (final path in const [
        '/1/clouddrive/member',
        '/1/clouddrive/config',
        '/1/clouddrive/privilege',
      ]) {
        try {
          final data = await _json('https://$host$path', query: _baseQuery);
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
          if (up.contains('VIP')) return 'VIP（大文件可能仍受限）';
          return '普通账号（单文件受体积限制）';
        } catch (_) {
          // 换下一个
        }
      }
    }
    return null;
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

/// 一个可播放的清晰度变体。
class QuarkVariant {
  const QuarkVariant({
    required this.resolution,
    required this.url,
    this.format = '',
    this.width = 0,
    this.height = 0,
    this.size = 0,
    this.bitrate = 0,
    this.codec = '',
    this.audioCodec = '',
    this.userAgent,
    this.referer,
  });

  final String resolution;
  final String url;
  final String format;
  final int width;
  final int height;
  final int size;
  final int bitrate;
  final String codec;
  final String audioCodec;
  final String? userAgent;
  final String? referer;

  String get label {
    final r = resolution.toLowerCase();
    switch (r) {
      case 'original':
      case 'raw':
        return '原画';
      case '4k':
        return '4K';
      case '2k':
        return '2K';
      case 'super':
        return '超清';
      case 'high':
        return '高清';
      case 'normal':
        return '标清';
      case 'low':
        return '流畅';
      default:
        return resolution.isEmpty ? '自动' : resolution;
    }
  }

  String get detail {
    final bits = <String>[];
    if (resolution.isNotEmpty) bits.add(label);
    if (width > 0 && height > 0) bits.add('${width}x$height');
    if (bitrate > 0) bits.add('${(bitrate / 1000).toStringAsFixed(0)}kbps');
    if (codec.isNotEmpty) bits.add(codec);
    if (format.isNotEmpty && format != 'direct') bits.add(format);
    return bits.join(' · ');
  }
}

class QuarkStream {
  const QuarkStream({
    required this.fid,
    required this.variants,
    required this.picked,
    this.defaultResolution = '',
  });

  final String fid;
  final List<QuarkVariant> variants;
  final QuarkVariant picked;
  final String defaultResolution;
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
