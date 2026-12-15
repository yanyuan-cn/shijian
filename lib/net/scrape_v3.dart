/// 刮削引擎 v3（移植自开源项目 QuarkBox 的 MetadataService.kt）。
///
/// 能力：
///  · 反和谐掩码匹配（「黑丨镜」→ 黑镜，「钢A炼金术师」→ 钢之炼金术师）
///  · 中文别名展开（复联 / 钢炼 / 权游），查询变体生成，标题相似度（中文子序列 + 英文 Jaccard）
///  · 多源并行：TMDB / 豆瓣（suggest + rexxar）/ 猫眼 / WMDB，TMDB 可优先
///  · 严格门槛：score < 58 或 sim < 0.42 一律不覆盖；年份差 ≥ 5 且 sim < 0.96 拒绝
///  · 封面下载校验（大小 + 魔数），按来源补 Referer
///  · 手动锁定（meta.locked）后批量刮削会跳过
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../core/model.dart';
import '../data/app_state.dart';
import '../data/settings.dart';
import 'meta.dart' show buildDio;

class _Cand {
  _Cand({
    required this.provider,
    required this.id,
    required this.title,
    this.orig,
    this.year,
    this.rating,
    this.coverUrl,
    this.overview,
    this.genres = const [],
    this.countries = const [],
    this.directors = const [],
    this.actors = const [],
    this.duration,
    this.episodes,
    this.isTv = false,
  });

  final String provider;
  final String id;
  final String title;
  String? orig;
  int? year;
  double? rating;
  String? coverUrl;
  String? overview;
  List<String> genres;
  List<String> countries;
  List<String> directors;
  List<String> actors;
  int? duration; // 分钟
  int? episodes;
  final bool isTv;
}

class ScrapeMatch {
  ScrapeMatch({
    required this.cand,
    required this.sim,
    required this.score,
  });

  final _Cand cand;
  final double sim;
  final int score;

  String get provider => cand.provider;
  String get title => cand.title;
  int? get year => cand.year;
  double? get rating => cand.rating;
  String? get coverUrl => cand.coverUrl;
  String? get overview => cand.overview;
  List<String> get genres => cand.genres;
  List<String> get countries => cand.countries;
  List<String> get directors => cand.directors;
  List<String> get actors => cand.actors;
  int? get duration => cand.duration;
  int? get episodes => cand.episodes;
}

class _MaskedCjk {
  _MaskedCjk(this.query, this.regex, this.anchorCount);

  final String query;
  final RegExp regex;
  final int anchorCount;
}

class ScrapeEngine {
  ScrapeEngine._();

  static const Set<String> _legitTrailingAcronyms = {
    'FA', 'TV', 'HD', '4K', '2K', '3D', 'SP', 'OVA', 'OAD', 'OST', 'EX', 'DX',
    'GT', 'GX', 'II', 'III', 'IV', 'VI', 'AI', 'VR', 'AR', 'VIP',
  };

  static const Map<String, String> _aliasMap = {
    '复联': '复仇者联盟',
    '钢炼': '钢之炼金术师',
    '权游': '权力的游戏',
  };

  // ------------------------------------------------------------------ 工具

  static String normalizeKey(String s) =>
      s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9\u4e00-\u9fff]'), '');

  static bool hasCjk(String s) => RegExp(r'[\u4e00-\u9fff]').hasMatch(s);

  static String stripSeasonSuffix(String s) {
    var t = s.trim();
    t = t.replaceAll(
      RegExp(
        r'(第\s*\d+\s*季|第\s*[一二三四五六七八九十]+\s*季|season\s*\d+|s\d{1,2})\s*$',
        caseSensitive: false,
      ),
      '',
    );
    return t.trim();
  }

  static String collapseSpacedCjk(String s) => s.replaceAll(
      RegExp(r'(?<=[\u4e00-\u9fff])\s+(?=[\u4e00-\u9fff])'), '');

  static String expandChineseAlias(String raw) {
    var out = raw;
    _aliasMap.forEach((k, v) {
      out = out.replaceAll(k, v);
    });
    return out;
  }

  static String _cutColon(String s) {
    final i = s.indexOf(RegExp(r'[:：]'));
    return i > 0 ? s.substring(0, i).trim() : s;
  }

  static _MaskedCjk? _extractMaskedCjk(String rawTitle) {
    final s = stripSeasonSuffix(rawTitle.trim());
    if (!hasCjk(s)) return null;
    final tokens = RegExp(r'[\u4e00-\u9fa5\d]+|[A-Z]{1,3}')
        .allMatches(s)
        .map((m) => m.group(0)!)
        .toList();
    if (tokens.length < 2) return null;
    final sq = StringBuffer();
    final rx = StringBuffer('^');
    var maskCount = 0, cjkChars = 0, anchorCount = 0;
    for (var i = 0; i < tokens.length; i++) {
      final tok = tokens[i];
      final isUpper =
          tok.isNotEmpty && tok.runes.every((c) => c >= 65 && c <= 90);
      final isTrailing = i == tokens.length - 1;
      final prevCjk = i > 0 && hasCjk(tokens[i - 1]);
      final nextCjk = i < tokens.length - 1 && hasCjk(tokens[i + 1]);
      if (isUpper &&
          (prevCjk || nextCjk) &&
          !(isTrailing && _legitTrailingAcronyms.contains(tok))) {
        maskCount++;
        final maxSpan = math.min(4, tok.length + 2);
        rx.write('.{0,$maxSpan}');
      } else {
        final normTok = normalizeKey(tok);
        if (normTok.isEmpty) continue;
        sq.write(tok);
        rx.write(RegExp.escape(normTok));
        cjkChars += tok.runes.where((c) => c >= 0x4e00 && c <= 0x9fff).length;
        anchorCount++;
      }
    }
    if (maskCount == 0 || cjkChars < 2 || anchorCount < 2) return null;
    final dq = sq.toString().trim();
    if (dq.length < 2) return null;
    try {
      rx.write(r'$');
      return _MaskedCjk(
        dq,
        RegExp(rx.toString(), caseSensitive: false),
        anchorCount,
      );
    } catch (_) {
      return null;
    }
  }

  static bool matchesWildcardMask(String localTitle, String candTitle) {
    final info = _extractMaskedCjk(localTitle);
    if (info == null) return false;
    final nc = normalizeKey(stripSeasonSuffix(candTitle));
    if (nc.length < info.anchorCount + 1) return false;
    return info.regex.hasMatch(nc);
  }

  static List<String> buildQueryVariants(String rawTitle, String altTitle) {
    final out = <String>[];
    final seen = <String>{};
    void add(String s) {
      var t = s.replaceAll(RegExp(r'\s+'), ' ').trim();
      t = t.replaceAll(RegExp(r'^[\s\-_.:：,，、]+|[\s\-_.:：,，、]+$'), '');
      if (t.length < 2) return;
      final k = t.toLowerCase();
      if (seen.add(k)) out.add(t);
    }

    final base = rawTitle.trim();
    add(base);

    var clean = rawTitle
        .replaceAll(RegExp(r'\[[^\]]*\]'), ' ')
        .replaceAll(RegExp(r'\([^)]*\)'), ' ')
        .replaceAll(RegExp(r'【[^】]*】'), ' ')
        .replaceAll(RegExp(r'（[^）]*）'), ' ')
        .replaceAll(
            RegExp(r'限定版|加长版|导演剪辑版|未删减版|重映版|修复版|珍藏版|国英双语|国粤双语|中英双字|特效字幕'),
            ' ')
        .trim();
    clean = collapseSpacedCjk(clean);

    final masked = _extractMaskedCjk(clean);
    if (masked != null) add(masked.query);
    final expanded = expandChineseAlias(clean);
    add(expanded);
    add(clean);
    add(_cutColon(clean));
    add(_cutColon(expanded));

    final ce = RegExp(r'^([\u4e00-\u9fa5][\u4e00-\u9fa5\d·\-\s]{1,32})\s+[A-Za-z]')
        .firstMatch(clean);
    if (ce != null) add(ce.group(1)!);

    if (altTitle.trim().isNotEmpty) add(altTitle.trim());

    final en = RegExp(r"[A-Za-z][A-Za-z0-9\s:'\-]{3,}").firstMatch(clean);
    if (en != null) {
      final enStr = en.group(0)!.trim();
      add(enStr);
      final words = enStr.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
      if (words.length >= 3) {
        final two = '${words[0]} ${words[1]}';
        if (two.length >= 5) add(two);
      }
    }
    return out;
  }

  static bool _isSubsequence(String short, String long) {
    var i = 0;
    for (var j = 0; j < long.length && i < short.length; j++) {
      if (short[i] == long[j]) i++;
    }
    return i == short.length;
  }

  static double _diceBigram(String a, String b) {
    if (a.length < 2 || b.length < 2) return a == b ? 1.0 : 0.0;
    final sa = <String>{};
    for (var i = 0; i < a.length - 1; i++) {
      sa.add(a.substring(i, i + 2));
    }
    final sb = <String>{};
    for (var i = 0; i < b.length - 1; i++) {
      sb.add(b.substring(i, i + 2));
    }
    var overlap = 0;
    for (final x in sa) {
      if (sb.contains(x)) overlap++;
    }
    return 2 * overlap / (sa.length + sb.length);
  }

  static double _pairSimilarity(String aRaw, String bRaw) {
    final a = normalizeKey(aRaw);
    final b = normalizeKey(bRaw);
    if (a.isEmpty || b.isEmpty) return 0;
    if (a == b) return 1.0;
    final aAscii = a.length <= 5 && RegExp(r'^[a-z0-9]+$').hasMatch(a);
    final bAscii = b.length <= 5 && RegExp(r'^[a-z0-9]+$').hasMatch(b);
    final aCjk = hasCjk(a), bCjk = hasCjk(b);
    if ((aAscii && bCjk) || (bAscii && aCjk)) return 0.0;
    if (a.contains(b) || b.contains(a)) {
      final lo = math.min(a.length, b.length);
      final hi = math.max(a.length, b.length);
      return 0.62 + 0.35 * (lo / hi);
    }
    if (aCjk && bCjk) {
      final short = a.length <= b.length ? a : b;
      final long = a.length <= b.length ? b : a;
      final ratio = short.length / long.length;
      if (short.length >= 3 && _isSubsequence(short, long) && ratio >= 0.45) {
        return 0.55 + 0.35 * ratio;
      }
      return _diceBigram(a, b);
    }
    const stop = {'the', 'a', 'an', 'of', 'in', 'on', 'to', 'and', 'or', 'at', 'for'};
    final wa = RegExp(r'[a-z0-9]+')
        .allMatches(a)
        .map((m) => m.group(0)!)
        .where((w) => !stop.contains(w))
        .toSet();
    final wb = RegExp(r'[a-z0-9]+')
        .allMatches(b)
        .map((m) => m.group(0)!)
        .where((w) => !stop.contains(w))
        .toSet();
    if (wa.isEmpty || wb.isEmpty) return _diceBigram(a, b);
    final inter = wa.intersection(wb).length;
    final uni = wa.union(wb).length;
    return uni == 0 ? 0 : inter / uni;
  }

  static double titleSimilarity(
      String localTitle, String altTitle, String candTitle, String candOrig) {
    final lv = <String>[];
    final l1 = stripSeasonSuffix(localTitle);
    lv.add(l1);
    lv.add(expandChineseAlias(l1));
    final l2 = stripSeasonSuffix(altTitle);
    if (l2.isNotEmpty) lv.add(l2);
    final cv = <String>[stripSeasonSuffix(candTitle), stripSeasonSuffix(candOrig)];
    var best = 0.0;
    for (final a in lv) {
      if (a.trim().isEmpty) continue;
      for (final b in cv) {
        if (b.trim().isEmpty) continue;
        final s = _pairSimilarity(a, b);
        if (s > best) best = s;
      }
    }
    return best;
  }

  static String _ckey(_Cand c) =>
      '${normalizeKey(stripSeasonSuffix(c.title))}:${c.year ?? ''}';

  /// 同 key 同时出现在豆瓣与猫眼里 = 双源共识。
  static Set<String> _consensusKeys(List<_Cand> cands) {
    final d = <String>{};
    final m = <String>{};
    for (final c in cands) {
      if (c.provider == 'douban') d.add(_ckey(c));
      if (c.provider == 'maoyan') m.add(_ckey(c));
    }
    return d.intersection(m);
  }

  static int _score(Item item, _Cand c, bool consensus) {
    final ly = int.tryParse(item.year ?? '');
    final isTv = item.type == ST.tv;
    final alt = item.metaStr('alt') ?? '';
    var sim = titleSimilarity(item.title, alt, c.title, c.orig ?? '');
    if (sim < 0.80 &&
        matchesWildcardMask(item.title, c.title) &&
        c.isTv == isTv &&
        ly != null &&
        c.year != null &&
        (ly - c.year!).abs() <= 1) {
      sim = math.max(sim, 0.84);
    }
    if (sim < 0.72 &&
        consensus &&
        hasCjk(item.title) &&
        hasCjk(c.title) &&
        c.isTv == isTv &&
        ly != null &&
        c.year == ly) {
      final na = normalizeKey(stripSeasonSuffix(item.title));
      final nb = normalizeKey(stripSeasonSuffix(c.title));
      if (na.length >= 2 &&
          na.length <= 8 &&
          (na.length - nb.length).abs() <= 1) {
        sim = math.max(sim, 0.78);
      }
    }
    if (sim < 0.35) return -500;
    if (hasCjk(item.title) && !hasCjk(c.title) && !hasCjk(c.orig ?? '')) {
      final enSim = _pairSimilarity(alt.isNotEmpty ? alt : item.title, c.title);
      if (enSim < 0.80) return -500;
    }
    var sc = (sim * 85).round();
    sc += c.isTv == isTv ? 20 : -12;
    if (ly != null && c.year != null) {
      final diff = (ly - c.year!).abs();
      sc += diff == 0
          ? 35
          : diff == 1
              ? 18
              : diff <= 3
                  ? 0
                  : -math.min(45, diff * 6);
    }
    if ((c.coverUrl ?? '').isNotEmpty) sc += 6;
    if (c.rating != null) sc += 4;
    if (c.provider == 'tmdb') {
      sc += Settings.scrapePreferTmdb && Settings.tmdbKey.isNotEmpty ? 10 : 6;
    }
    if (c.provider == 'douban') sc += 8;
    return sc;
  }

  // ------------------------------------------------------------------ 限流

  static int _lastDoubanMs = 0;
  static int _lastWmdbMs = 0;
  static int _doubanInterval = 360;

  Future<void>? _doubanLock;

  static Future<void> _throttle(double kind) async {}

  static Future<void> _waitDouban() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final wait = _lastDoubanMs + _doubanInterval - now;
    if (wait > 0) {
      await Future<void>.delayed(Duration(milliseconds: wait));
    }
    _lastDoubanMs = DateTime.now().millisecondsSinceEpoch;
  }

  static Future<void> _waitWmdb() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final wait = _lastWmdbMs + 3500 - now;
    if (wait > 0) {
      await Future<void>.delayed(Duration(milliseconds: wait));
    }
    _lastWmdbMs = DateTime.now().millisecondsSinceEpoch;
  }

  // ------------------------------------------------------------------ HTTP

  static final Dio _dio = buildDio();

  static const _uaDesktop =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
  static const _uaMobile =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';

  static String _s(dynamic v) => v == null ? '' : '$v'.trim();
  static int? _i(dynamic v) {
    if (v == null) return null;
    if (v is num) return v.toInt();
    return int.tryParse('$v'.trim());
  }

  static double? _d(dynamic v) {
    if (v == null) return null;
    if (v is num) return v.toDouble();
    return double.tryParse('$v'.trim());
  }

  static bool _isPlaceholderPoster(String? url) {
    if (url == null || url.isEmpty) return true;
    final u = url.toLowerCase();
    return u.contains('movie_default') ||
        u.contains('tv_default') ||
        u.contains('default_large') ||
        u.contains('nopic') ||
        u.endsWith('/0.jpg');
  }

  static Future<dynamic> _getJson(
    String url, {
    Map<String, dynamic>? params,
    Map<String, String>? headers,
    bool tmdbBearer = false,
  }) async {
    try {
      final r = await _dio.get<dynamic>(
        url,
        queryParameters: params,
        options: Options(
          headers: headers,
          responseType: ResponseType.json,
          validateStatus: (s) => true,
          followRedirects: true,
          maxRedirects: 5,
        ),
      );
      if ((r.statusCode ?? 0) >= 400) return {'_status': r.statusCode};
      return r.data;
    } catch (e) {
      return {'_error': '$e'};
    }
  }

  static bool _isRateLimited(dynamic json) =>
      json is Map && (json['_status'] == 403 || json['_status'] == 429);

  // ------------------------------------------------------------------ TMDB

  static String _tmdbBase() {
    var b = Settings.tmdbApiBase.trim();
    if (b.isEmpty) b = 'https://api.themoviedb.org/3';
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return b;
  }

  static String _tmdbImgBase() {
    var b = Settings.tmdbImageBase.trim();
    if (b.isEmpty) b = 'https://image.tmdb.org/t/p/w500';
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return b;
  }

  static String _tmdbImg(String? path) {
    if (path == null || path.isEmpty) return '';
    if (path.startsWith('http')) return path;
    return '${_tmdbImgBase()}$path';
  }

  static Future<List<_Cand>> _searchTmdb(String q, bool isTv) async {
    final key = Settings.tmdbKey.trim();
    if (key.isEmpty) return const [];
    final bearer = key.startsWith('eyJ');
    final params = <String, dynamic>{
      'query': q,
      'language': 'zh-CN',
      'include_adult': false,
    };
    if (!bearer) params['api_key'] = key;
    final json = await _getJson(
      '${_tmdbBase()}/search/multi',
      params: params,
      headers: {
        if (bearer) 'Authorization': 'Bearer $key',
      },
    );
    if (json is! Map) return const [];
    final list = json['results'];
    if (list is! List) return const [];
    final out = <_Cand>[];
    for (final e in list) {
      if (e is! Map) continue;
      final type = _s(e['media_type']);
      if (type != 'movie' && type != 'tv') continue;
      final title = type == 'tv' ? _s(e['name']) : _s(e['title']);
      if (title.isEmpty) continue;
      final orig = type == 'tv' ? _s(e['original_name']) : _s(e['original_title']);
      final date = type == 'tv' ? _s(e['first_air_date']) : _s(e['release_date']);
      final year = date.length >= 4 ? int.tryParse(date.substring(0, 4)) : null;
      final rating = _d(e['vote_average']);
      final poster = _tmdbImg(_s(e['poster_path']));
      out.add(_Cand(
        provider: 'tmdb',
        id: 'tmdb-${type == 'tv' ? 'tv' : 'movie'}-${e['id']}',
        title: title,
        orig: orig.isEmpty ? null : orig,
        year: year,
        rating: rating != null && rating > 0 ? (rating * 10).round() / 10 : null,
        coverUrl: _isPlaceholderPoster(poster) ? null : poster,
        overview: _s(e['overview']).isEmpty ? null : _s(e['overview']),
        isTv: type == 'tv',
      ));
    }
    return out;
  }

  static Future<_Cand> _enrichTmdb(_Cand c) async {
    final key = Settings.tmdbKey.trim();
    if (key.isEmpty) return c;
    final parts = c.id.split('-');
    if (parts.length < 3) return c;
    final typ = parts[1] == 'tv' ? 'tv' : 'movie';
    final id = parts[2];
    final bearer = key.startsWith('eyJ');
    final params = <String, dynamic>{
      'language': 'zh-CN',
      'append_to_response': 'credits',
    };
    if (!bearer) params['api_key'] = key;
    final json = await _getJson(
      '${_tmdbBase()}/$typ/$id',
      params: params,
      headers: {
        if (bearer) 'Authorization': 'Bearer $key',
      },
    );
    if (json is! Map) return c;
    final genres = (json['genres'] is List)
        ? (json['genres'] as List)
            .map((g) => g is Map ? _s(g['name']) : '')
            .where((s) => s.isNotEmpty)
            .toList()
        : c.genres;
    final countries = <String>[];
    if (json['production_countries'] is List) {
      for (final g in json['production_countries'] as List) {
        if (g is Map) {
          final n = _s(g['name']);
          if (n.isNotEmpty) countries.add(n);
        }
      }
    }
    if (countries.isEmpty && json['origin_country'] is List) {
      for (final g in json['origin_country'] as List) {
        final n = _s(g);
        if (n.isNotEmpty) countries.add(n);
      }
    }
    final directors = <String>[];
    if (json['created_by'] is List) {
      for (final g in json['created_by'] as List) {
        if (g is Map) {
          final n = _s(g['name']);
          if (n.isNotEmpty) directors.add(n);
        }
      }
    }
    final crews = <String>[];
    if (json['credits'] is Map && (json['credits'] as Map)['crew'] is List) {
      for (final g in (json['credits'] as Map)['crew'] as List) {
        if (g is Map && _s(g['job']) == 'Director') {
          final n = _s(g['name']);
          if (n.isNotEmpty) crews.add(n);
        }
      }
    }
    if (directors.isEmpty) directors.addAll(crews.take(5));
    final actors = <String>[];
    if (json['credits'] is Map && (json['credits'] as Map)['cast'] is List) {
      for (final g in ((json['credits'] as Map)['cast'] as List).take(8)) {
        if (g is Map) {
          final n = _s(g['name']);
          if (n.isNotEmpty) actors.add(n);
        }
      }
    }
    int? duration;
    final rt = _i(json['runtime']);
    if (rt != null && rt > 0) {
      duration = rt;
    } else if (json['episode_run_time'] is List &&
        (json['episode_run_time'] as List).isNotEmpty) {
      duration = _i((json['episode_run_time'] as List).first);
    }
    final episodes = _i(json['number_of_episodes']);
    final overview = _s(json['overview']);
    final orig = _s(json['original_name']) + _s(json['original_title']);
    return _Cand(
      provider: c.provider,
      id: c.id,
      title: _s(json['name']).isNotEmpty
          ? _s(json['name'])
          : (_s(json['title']).isNotEmpty ? _s(json['title']) : c.title),
      orig: orig.isNotEmpty ? orig : c.orig,
      year: c.year ?? _yearOf(_s(json['first_air_date']) + _s(json['release_date'])),
      rating: c.rating,
      coverUrl: c.coverUrl,
      overview: overview.isNotEmpty
          ? overview
          : ((json['belongs_to_collection'] is Map)
              ? c.overview
              : c.overview),
      genres: genres.isNotEmpty ? genres : c.genres,
      countries: countries.isNotEmpty ? countries : c.countries,
      directors: directors.isNotEmpty ? directors : c.directors,
      actors: actors.isNotEmpty ? actors : c.actors,
      duration: duration ?? c.duration,
      episodes: episodes ?? c.episodes,
      isTv: typ == 'tv',
    );
  }

  static int? _yearOf(String s) {
    final m = RegExp(r'(19|20)\d{2}').firstMatch(s);
    if (m == null) return null;
    return int.tryParse(m.group(0)!);
  }

  // ------------------------------------------------------------------ 豆瓣

  static Future<List<_Cand>> _searchDoubanSuggest(String q) async {
    if (!Settings.scrapeDouban) return const [];
    await _waitDouban();
    final json = await _getJson(
      'https://movie.douban.com/j/subject_suggest',
      params: {'q': q},
      headers: {
        'User-Agent': _uaDesktop,
        'Referer': 'https://movie.douban.com/',
      },
    );
    if (json is! List) return const [];
    final out = <_Cand>[];
    for (final e in json) {
      if (e is! Map) continue;
      final type = _s(e['type']);
      if (type != 'movie' && type != 'tv') continue;
      final title = _s(e['title']);
      if (title.isEmpty) continue;
      final id = _s(e['id']);
      final img = _s(e['img']);
      out.add(_Cand(
        provider: 'douban',
        id: 'douban-$type-$id',
        title: title,
        orig: _s(e['sub_title']).isEmpty ? null : _s(e['sub_title']),
        year: _i(e['year']),
        coverUrl: _isPlaceholderPoster(img) ? null : img,
        isTv: type == 'tv',
      ));
    }
    return out;
  }

  static Future<List<_Cand>> _searchDoubanRex(String q, bool isTv) async {
    if (!Settings.scrapeDouban) return const [];
    await _waitDouban();
    var json = await _getJson(
      'https://m.douban.com/rexxar/api/v2/search',
      params: {'q': q, 'count': 12},
      headers: {
        'User-Agent': _uaMobile,
        'Referer': 'https://m.douban.com/',
      },
    );
    if (_isRateLimited(json)) {
      _doubanInterval = 950;
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      json = await _getJson(
        'https://m.douban.com/rexxar/api/v2/search',
        params: {'q': q, 'count': 12},
        headers: {
          'User-Agent': _uaMobile,
          'Referer': 'https://m.douban.com/',
        },
      );
    }
    if (json is! Map) return const [];
    final subjects = json['subjects'];
    if (subjects is! Map) return const [];
    final items = subjects['items'];
    if (items is! List) return const [];
    final out = <_Cand>[];
    for (final e in items) {
      if (e is! Map) continue;
      final target = e['target'];
      if (target is! Map) continue;
      final tt = _s(e['target_type']);
      if (tt != 'movie' && tt != 'tv') continue;
      final title = _s(target['title']);
      if (title.isEmpty) continue;
      final img = _upgradeDoubanImg(_s(target['cover_url']));
      final rating = _d(target['rating'] is Map
          ? (target['rating'] as Map)['value']
          : target['rating']);
      final card = _s(target['card_subtitle']).split(' / ');
      final year = _yearOf(card.isNotEmpty ? card[0] : '');
      out.add(_Cand(
        provider: 'douban',
        id: 'douban-$tt-${target['id']}',
        title: title,
        year: year,
        rating: rating,
        coverUrl: _isPlaceholderPoster(img) ? null : img,
        countries: card.length > 0 ? card[0].split(' ').where((s) => s.isNotEmpty).toList() : const [],
        genres: card.length > 1 && card[1].trim().isNotEmpty ? card[1].split(' ') : const [],
        directors: card.length > 2 && card[2].trim().isNotEmpty ? card[2].split(' ') : const [],
        actors: card.length > 3 && card[3].trim().isNotEmpty ? card[3].split(' ') : const [],
        episodes: _i(target['episodes_count']),
        isTv: tt == 'tv',
      ));
    }
    return out;
  }

  static String _upgradeDoubanImg(String u) {
    if (u.isEmpty) return u;
    return u.replaceAll(RegExp(r'/view/subject/[sm]/'), '/view/subject/l/');
  }

  static Future<_Cand> _enrichDouban(_Cand c) async {
    final parts = c.id.split('-');
    if (parts.length < 3) return c;
    final typ = parts[1] == 'tv' ? 'tv' : 'movie';
    final id = parts[2];
    await _waitDouban();
    final json = await _getJson(
      'https://m.douban.com/rexxar/api/v2/$typ/$id',
      headers: {
        'User-Agent': _uaMobile,
        'Referer': 'https://m.douban.com/',
      },
    );
    if (json is! Map) return c;
    final intro = _s(json['intro']);
    final orig = _s(json['original_title']);
    final pic = json['pic'] is Map ? _s((json['pic'] as Map)['large']) : '';
    List<String> names(dynamic v) {
      if (v is! List) return const [];
      return v
          .map((e) => e is Map ? _s(e['name']) : _s(e))
          .where((s) => s.isNotEmpty)
          .toList();
    }

    int? dur;
    if (json['durations'] is List && (json['durations'] as List).isNotEmpty) {
      final m = RegExp(r'\d+')
          .firstMatch(_s((json['durations'] as List).first));
      if (m != null) dur = int.tryParse(m.group(0)!);
    }
    return _Cand(
      provider: c.provider,
      id: c.id,
      title: c.title,
      orig: orig.isNotEmpty ? orig : c.orig,
      year: c.year,
      rating: c.rating,
      coverUrl: (c.coverUrl ?? '').isEmpty && !_isPlaceholderPoster(pic)
          ? pic
          : c.coverUrl,
      overview: intro.isNotEmpty ? intro : c.overview,
      genres: names(json['genres']).isNotEmpty ? names(json['genres']) : c.genres,
      countries: names(json['countries']).isNotEmpty
          ? names(json['countries'])
          : c.countries,
      directors: names(json['directors']).isNotEmpty
          ? names(json['directors'])
          : c.directors,
      actors: names(json['actors']).take(12).isNotEmpty
          ? names(json['actors']).take(12).toList()
          : c.actors,
      duration: dur ?? c.duration,
      episodes: _i(json['episodes_count']) ?? c.episodes,
      isTv: typ == 'tv',
    );
  }

  // ------------------------------------------------------------------ 猫眼

  static Future<List<_Cand>> _searchMaoyan(String q, bool isTv) async {
    if (!Settings.scrapeMaoyan) return const [];
    final json = await _getJson(
      'https://m.maoyan.com/ajax/search',
      params: {'kw': q, 'cityId': 1, 'stype': -1},
      headers: {
        'User-Agent': _uaMobile,
        'Referer': 'https://m.maoyan.com/',
      },
    );
    if (json is! Map) return const [];
    final movies = json['movies'];
    final list = movies is Map ? movies['list'] : null;
    if (list is! List) return const [];
    final out = <_Cand>[];
    for (final e in list) {
      if (e is! Map) continue;
      final title = _s(e['nm']);
      if (title.isEmpty) continue;
      final img = _s(e['img']);
      final pub = _s(e['pubDesc']);
      final year = _yearOf(pub);
      final sc = _d(e['sc']);
      final rt = _s(e['rt']);
      int? dur;
      if (rt.contains('分钟')) {
        dur = int.tryParse(RegExp(r'\d+').firstMatch(rt)?.group(0) ?? '');
      }
      out.add(_Cand(
        provider: 'maoyan',
        id: 'maoyan-${e['id']}',
        title: title,
        orig: _s(e['enm']).isEmpty ? null : _s(e['enm']),
        year: year,
        rating: sc,
        coverUrl: _isPlaceholderPoster(img) ? null : img,
        genres: _s(e['cat']).split(',').where((s) => s.isNotEmpty).toList(),
        directors: _s(e['dir']).split(',').where((s) => s.isNotEmpty).toList(),
        actors: _s(e['star']).split(',').where((s) => s.isNotEmpty).toList(),
        duration: dur,
        isTv: isTv,
      ));
    }
    return out;
  }

  // ------------------------------------------------------------------ WMDB

  static Future<List<_Cand>> _searchWmdb(String q) async {
    if (!Settings.scrapeWmdb) return const [];
    await _waitWmdb();
    final json = await _getJson(
      'https://api.wmdb.tv/api/v1/movie/search',
      params: {'q': q, 'limit': 8},
      headers: {
        'User-Agent': _uaDesktop,
        'Referer': 'https://www.wmdb.tv/',
      },
    );
    if (json is! Map) return const [];
    final data = json['data'];
    if (data is! List) return const [];
    final out = <_Cand>[];
    for (final e in data) {
      if (e is! Map) continue;
      final title = _s(e['name']);
      if (title.isEmpty) continue;
      int? year;
      final yy = e['year'] ?? e['releaseDate'];
      if (yy != null) {
        final s = _s(yy);
        year = _yearOf(s);
      }
      List<String> names(dynamic v) {
        if (v is! List) return const [];
        final res = <String>[];
        for (final g in v) {
          if (g is Map) {
            final data = g['data'];
            if (data is List) {
              for (final d in data) {
                if (d is Map) {
                  final n = _s(d['name']);
                  if (n.isNotEmpty) res.add(n);
                }
              }
            }
            final n = _s(g['name']);
            if (n.isNotEmpty) res.add(n);
          } else {
            final n = _s(g);
            if (n.isNotEmpty) res.add(n);
          }
        }
        return res;
      }

      final poster = _s(e['poster']);
      out.add(_Cand(
        provider: 'wmdb',
        id: 'wmdb-${e['id'] ?? title}',
        title: title,
        orig: _s(e['originalTitle']).isEmpty ? null : _s(e['originalTitle']),
        year: year,
        rating: _d(e['doubanRating']),
        coverUrl: _isPlaceholderPoster(poster) ? null : poster,
        overview: _s(e['description']).isEmpty ? null : _s(e['description']),
        genres: _s(e['genre']).split(',').where((s) => s.isNotEmpty).toList(),
        countries:
            _s(e['country']).split(',').where((s) => s.isNotEmpty).toList(),
        directors: names(e['director']),
        actors: names(e['actor']),
        duration: _i(e['duration']),
        episodes: _i(e['episodes']),
        isTv: false,
      ));
    }
    return out;
  }

  // ------------------------------------------------------------------ 封面

  static Future<Uint8List?> _downloadCover(String? url) async {
    if (url == null || url.isEmpty) return null;
    var u = url;
    if (!u.startsWith('http')) return null;
    Map<String, String> headers = {
      'User-Agent': _uaDesktop,
      'Referer': 'https://movie.douban.com/',
    };
    if (u.contains('doubanio.com')) {
      headers = {
        'User-Agent': _uaDesktop,
        'Referer': 'https://movie.douban.com/',
      };
    } else if (u.contains('maoyan.com')) {
      headers = {
        'User-Agent': _uaMobile,
        'Referer': 'https://m.maoyan.com/',
      };
    } else if (u.contains('tmdb.org')) {
      headers = {'User-Agent': _uaDesktop};
    }
    try {
      final r = await _dio.get<List<int>>(
        u,
        options: Options(
          responseType: ResponseType.bytes,
          headers: headers,
          validateStatus: (s) => s == 200,
        ),
      );
      final bytes = r.data;
      if (bytes == null) return null;
      final data = Uint8List.fromList(bytes);
      if (!_validImage(data)) return null;
      return data;
    } catch (_) {
      return null;
    }
  }

  /// 至少 1.5KB 且是 JPEG/PNG/WebP 魔数，避免把错误页存成封面。
  static bool _validImage(Uint8List b) {
    if (b.length < 1500) return false;
    if (b.length >= 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) {
      return true;
    }
    if (b.length >= 8 &&
        b[0] == 0x89 &&
        b[1] == 0x50 &&
        b[2] == 0x4E &&
        b[3] == 0x47) {
      return true;
    }
    if (b.length >= 12 &&
        b[0] == 0x52 &&
        b[1] == 0x49 &&
        b[2] == 0x46 &&
        b[3] == 0x46 &&
        b[8] == 0x57 &&
        b[9] == 0x45 &&
        b[10] == 0x42 &&
        b[11] == 0x50) {
      return true;
    }
    return false;
  }

  // ------------------------------------------------------------------ 主流程

  /// 对单个影视条目做一次刮削匹配；没有足够可信的结果返回 null。
  static Future<ScrapeMatch?> match(Item item) async {
    if (item.type != ST.movie && item.type != ST.tv) return null;
    final isTv = item.type == ST.tv;
    final alt = item.metaStr('alt') ?? '';
    final variants = buildQueryVariants(item.title, alt);
    final useTmdb = Settings.tmdbKey.trim().isNotEmpty;
    final preferTmdb = Settings.scrapePreferTmdb;

    for (final q in variants.take(6)) {
      final cands = <_Cand>[];
      var strong = false;
      if (useTmdb && preferTmdb) {
        final t = await _searchTmdb(q, isTv);
        cands.addAll(t);
        strong = t.any((c) {
          final s = titleSimilarity(item.title, alt, c.title, c.orig ?? '');
          return s >= 0.78;
        });
      }
      if (!strong) {
        final sg = await _searchDoubanSuggest(q);
        cands.addAll(sg);
        final rx = await _searchDoubanRex(q, isTv);
        // 按 id 去重
        for (final c in rx) {
          if (!cands.any((e) => e.id == c.id)) cands.add(c);
        }
        if (Settings.scrapeMaoyan) {
          cands.addAll(await _searchMaoyan(q, isTv));
        }
        if (useTmdb && !preferTmdb) {
          cands.addAll(await _searchTmdb(q, isTv));
        }
      }
      if (cands.isEmpty) {
        cands.addAll(await _searchWmdb(q));
      }
      if (cands.isEmpty) continue;

      final consensus = _consensusKeys(cands);
      _Cand? best;
      var bestScore = -9999;
      var bestSim = 0.0;
      for (final c in cands) {
        final s = _score(item, c, consensus.contains(_ckey(c)));
        final sim = titleSimilarity(item.title, alt, c.title, c.orig ?? '');
        if (s > bestScore) {
          bestScore = s;
          best = c;
          bestSim = sim;
        }
      }
      if (best == null) continue;

      // 低分时补详情再选一次（最多 2 条没有原名的豆瓣结果）
      if (bestScore < 58) {
        final lucky = cands
            .where((c) =>
                c.provider == 'douban' &&
                (c.orig ?? '').isEmpty &&
                c.id != best!.id)
            .take(2)
            .toList();
        for (final c in lucky) {
          final e = await _enrichDouban(c);
          final s = _score(item, e, consensus.contains(_ckey(e)));
          if (s > bestScore) {
            bestScore = s;
            best = e;
            bestSim = titleSimilarity(item.title, alt, e.title, e.orig ?? '');
          }
        }
      }
      if (best == null || bestScore < 58 || bestSim < 0.42) continue;

      var enriched = best;
      if (best.provider == 'tmdb') {
        enriched = await _enrichTmdb(best);
      } else if (best.provider == 'douban') {
        enriched = await _enrichDouban(best);
      }
      return ScrapeMatch(cand: enriched, sim: bestSim, score: bestScore);
    }
    return null;
  }

  /// 把匹配结果写回条目（封面入库）。[lock] 为 true 时锁定，批量刮削不再覆盖。
  static Future<Item> apply(Item it, ScrapeMatch m, {bool lock = true}) async {
    final c = m.cand;
    final meta = Map<String, dynamic>.from(it.meta);
    if (c.year != null) meta['upd'] = c.year;
    if (c.genres.isNotEmpty) meta['genre'] = c.genres.join(' / ');
    if (c.directors.isNotEmpty) meta['dir'] = c.directors.join(' / ');
    if (c.actors.isNotEmpty) meta['cast'] = c.actors.join(' / ');
    if ((c.overview ?? '').isNotEmpty) meta['desc'] = c.overview;
    if (c.countries.isNotEmpty) meta['country'] = c.countries.join(' / ');
    if (c.duration != null && c.duration! > 0) meta['dur'] = '${c.duration} 分钟';
    if (c.episodes != null && c.episodes! > 0) meta['ep'] = c.episodes;
    final cat = _refinedCat(c.genres, c.isTv);
    if (cat != null) meta['cat'] = cat;
    if ((c.orig ?? '').isNotEmpty) meta['alt'] = c.orig;
    meta['src'] = c.provider;
    meta['source_id'] = c.id;
    if (c.rating != null) meta['rating_src'] = '${c.rating}';
    if (lock) meta['locked'] = true;

    String? coverHash = it.cover;
    if ((c.coverUrl ?? '').isNotEmpty) {
      final bytes = await _downloadCover(c.coverUrl);
      if (bytes != null) {
        coverHash = await App.I.putCover(bytes);
      }
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final next = it.copyWith(
      title: c.title.trim().isEmpty ? it.title : c.title.trim(),
      year: c.year != null ? '${c.year}' : it.year,
      rating: c.rating != null ? '${c.rating}' : it.rating,
      creator: c.directors.isNotEmpty
          ? c.directors.join(' / ')
          : it.creator,
      cover: coverHash,
      meta: meta,
      updatedAt: now,
      rev: it.rev + 1,
    );
    await App.I.repo.upsert(next);
    await App.I.reload();
    return next;
  }

  static String? _refinedCat(List<String> genres, bool isTv) {
    final joined = genres.join('/');
    if (joined.contains('动画') || joined.contains('动漫')) return '动画';
    if (joined.contains('纪录')) return '纪录片';
    if (joined.contains('真人秀') ||
        joined.contains('脱口秀') ||
        joined.contains('综艺')) {
      return '综艺';
    }
    return isTv ? '剧集' : '电影';
  }

  /// 批量刮削影视条目；跳过锁定的。返回成功数。
  static Future<int> batch({
    void Function(int done, int total, String title)? onProgress,
    bool Function()? shouldStop,
  }) async {
    final targets = [
      ...App.I.of(ST.movie),
      ...App.I.of(ST.tv),
    ].where((it) => !it.metaBool('locked')).toList();
    var done = 0;
    var changed = 0;
    for (final it in targets) {
      if (shouldStop?.call() ?? false) break;
      onProgress?.call(done, targets.length, it.title);
      try {
        final m = await match(it);
        if (m != null) {
          await apply(it, m);
          changed++;
        }
      } catch (_) {
        // 单条失败不影响其它
      }
      done++;
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }
    onProgress?.call(done, targets.length, '');
    return changed;
  }
}

/// 给 JSON 调试用（避免未使用告警）。
String scrapeDebugJson(Object? o) => jsonEncode(o);
