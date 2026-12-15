import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:fast_gbk/fast_gbk.dart';

/// 在线字幕候选（迅雷公开字幕索引，参考 QuarkBox OnlineSubtitleService）。
class OnlineSub {
  const OnlineSub({
    required this.name,
    required this.url,
    required this.ext,
    this.language,
    this.durationSec,
    this.score = 0,
    this.source = 'xunlei',
  });

  final String name;
  final String url;
  final String ext;
  final String? language;
  final int? durationSec;
  final double score;
  final String source;

  String get label {
    final parts = <String>[
      if (language != null && language!.isNotEmpty) language!,
      ext.toUpperCase(),
      if (durationSec != null && durationSec! > 0) _fmtDur(durationSec!),
      if (score > 0) '评分 ${score.toStringAsFixed(0)}',
    ];
    return parts.join(' · ');
  }

  static String _fmtDur(int sec) {
    final m = sec ~/ 60;
    final s = sec % 60;
    return m >= 60
        ? '${m ~/ 60}:${(m % 60).toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}'
        : '$m:${s.toString().padLeft(2, '0')}';
  }
}

/// 在线字幕检索：迅雷公开字幕索引。
class OnlineSubtitleService {
  static const _allowed = {'srt', 'ass', 'ssa', 'vtt'};

  static final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 7),
      receiveTimeout: const Duration(seconds: 12),
      headers: {
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
        'Accept': 'application/json, text/plain, */*',
      },
      validateStatus: (_) => true,
    ),
  );

  /// 参考 QuarkBox：最多 4 个查询变体（带集号后缀 / 去括号清理 / 标题 / 标题+年份）。
  static List<String> buildQueries(String title,
      {int? season, int? episode, int? year}) {
    final out = <String>[];
    final seen = <String>{};
    void add(String q) {
      final v = q.trim();
      if (v.isEmpty || !seen.add(v.toLowerCase())) return;
      out.add(v);
    }

    final base = title.trim();
    if (base.isEmpty) return out;
    final clean = base
        .replaceAll(RegExp(r'[\[【][^\]】]*[\]】]'), ' ')
        .replaceAll(RegExp(r'\([^)]*\)'), ' ')
        .replaceAll(RegExp(r'（[^）]*）'), ' ')
        .replaceAll(
            RegExp(r'(2160p|1080p|720p|4k|uhd|hdr|web-?dl|bluray|remux|x265|x264|hevc|aac|dts)', caseSensitive: false),
            ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();

    if (episode != null) {
      final tag = '${season != null ? 'S${season.toString().padLeft(2, '0')}' : ''}'
          'E${episode.toString().padLeft(2, '0')}';
      add('$clean $tag');
      add('$base $tag');
    }
    add(clean);
    if (clean != base) add(base);
    if (year != null) add('$clean $year');
    if (year != null && base != clean) add('$base $year');
    return out.take(4).toList();
  }

  static Future<List<OnlineSub>> search(String title,
      {int? season, int? episode, int? year}) async {
    final queries = buildQueries(title, season: season, episode: episode, year: year);
    final seen = <String>{};
    final out = <OnlineSub>[];
    for (final q in queries) {
      try {
        final r = await _dio.get(
          'https://api-shoulei-ssl.xunlei.com/oracle/subtitle',
          queryParameters: {'name': q},
        );
        if (r.statusCode == 200) {
          final data = r.data;
          List<dynamic> list = const [];
          if (data is Map) {
            final d = data['data'];
            if (d is List) {
              list = d;
            } else if (d is Map && d['data'] is List) {
              list = d['data'] as List;
            }
          } else if (data is List) {
            list = data;
          }
          for (final it in list) {
            if (it is! Map) continue;
            final url = '${it['url'] ?? ''}'.trim();
            if (url.isEmpty || !url.startsWith('http')) continue;
            var ext = '${it['ext'] ?? ''}'.trim().toLowerCase();
            if (ext.isEmpty) ext = _extOf(url);
            if (!_allowed.contains(ext)) continue;
            if (!seen.add(url)) continue;
            final langs = it['languages'];
            final lang = langs is List && langs.isNotEmpty
                ? langs.map((e) => '$e').where((e) => e.trim().isNotEmpty).join('/')
                : null;
            out.add(OnlineSub(
              name: '${it['simple_name'] ?? it['name'] ?? '字幕'}'.trim(),
              url: url,
              ext: ext,
              language: lang,
              durationSec: _secFrom(it['duration']),
              score: _num(it['score']),
            ));
          }
        }
      } catch (_) {
        // 下一个查询变体继续
      }
      if (out.length >= 15) break;
    }
    return out.take(15).toList();
  }

  static String _extOf(String url) {
    final m = RegExp(r'\.(srt|ass|ssa|vtt)(?:\?|$)', caseSensitive: false).firstMatch(url);
    return m?.group(1)?.toLowerCase() ?? '';
  }

  static int? _secFrom(Object? ms) {
    final n = _num(ms);
    if (n <= 0) return null;
    return (n / 1000).round();
  }

  static double _num(Object? v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v) ?? 0;
    return 0;
  }

  static Future<String?> downloadText(String url) async {
    try {
      final r = await _dio.get<List<int>>(
        url,
        options: Options(
          responseType: ResponseType.bytes,
          receiveTimeout: const Duration(seconds: 20),
          headers: {'Referer': 'https://pan.quark.cn/'},
        ),
      );
      if (r.statusCode != 200 || r.data == null || r.data!.isEmpty) return null;
      final bytes = Uint8List.fromList(r.data!);
      // 先 UTF-8（严格），失败退 GBK，再退 latin1
      try {
        return utf8.decode(bytes);
      } catch (_) {}
      try {
        return gbk.decode(bytes);
      } catch (_) {}
      return latin1.decode(bytes, allowInvalid: true);
    } catch (_) {
      return null;
    }
  }
}
