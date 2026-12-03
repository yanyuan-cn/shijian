/// 影视/剧集文件名解析（纯 Dart，不依赖任何库）。
///
/// 目标：把
///   `流浪地球2.2023.2160p.WEB-DL.H265.mkv`
///   `[喵萌奶茶屋] 葬送的芙莉莲 - 03 [1080p].mp4`
///   `庆余年.S02E05.1080p.mkv`
/// 解析成 `ParsedName(title, year, season, episode, isTv)`。
library;

class ParsedName {
  const ParsedName({
    required this.title,
    this.year,
    this.season,
    this.episode,
    this.isTv = false,
  });

  final String title;
  final int? year;
  final int? season;
  final int? episode;
  final bool isTv;

  /// 用于和网盘文件配对：标题去空格、转小写。
  String get key => title.replaceAll(RegExp(r'\s+'), '').toLowerCase();

  @override
  String toString() => 'ParsedName($title, $year, S$season E$episode, tv=$isTv)';
}

/// 常见的画质/来源/编码片段，出现即从标题里剔除。
final _junk = RegExp(
  r'\b('
  r'2160p|1080p|720p|480p|4k|uhd|hdr|hdr10|dolby\.?vision|dv|'
  r'web-?dl|webrip|blu-?ray|bdrip|brrip|dvdrip|hdrip|remux|'
  r'x264|x265|h\.?264|h\.?265|hevc|avc|10bit|8bit|aac|ac3|dts|flac|'
  r'proper|repack|extended|uncut|internal|'
  r'国语|国配|中字|中英|双语|简繁|字幕'
  r')\b',
  caseSensitive: false,
);

int? _toInt(String? s) => s == null ? null : int.tryParse(s);

ParsedName parseMediaName(String rawName) {
  var name = rawName;
  // 去掉扩展名
  final dot = name.lastIndexOf('.');
  if (dot > 0) name = name.substring(0, dot);

  // 方括号/圆括号里的发布组信息，先抽出来当线索，再从标题里剔除
  final bracketGroups = <String>[];
  name = name.replaceAllMapped(RegExp(r'[\[\(【]([^\]\)】]{0,40})[\]\)】]'), (m) {
    bracketGroups.add(m.group(1)!.trim());
    return ' ';
  });

  final all = '$name ${bracketGroups.join(' ')}';

  // 季集（S01E05：年份/季后的字母不能当边界，否则 E 会被当成「后面还有字母」而失配）
  var season = _toInt(RegExp(r'(?<![a-z])s(\d{1,2})(?!\d)', caseSensitive: false)
      .firstMatch(all)
      ?.group(1));
  var episode = _toInt(
      RegExp(r'(?<![a-z])e(\d{1,4})(?!\d)', caseSensitive: false)
          .firstMatch(all)
          ?.group(1));
  // 第X集 / 第X话 / EP03 / 03话
  episode ??= _toInt(RegExp(r'第\s*(\d{1,4})\s*[集话話期]').firstMatch(all)?.group(1));
  episode ??= _toInt(RegExp(r'(?<![a-z])ep?\.?\s*(\d{1,4})(?![0-9])',
          caseSensitive: false)
      .firstMatch(all)
      ?.group(1));
  if (season == null) {
    final cn = RegExp(r'第\s*([一二三四五六七八九十\d]{1,3})\s*季').firstMatch(all);
    if (cn != null) season = _toInt(cn.group(1)) ?? _cnNum(cn.group(1)!);
  }

  // 年份（1900–2099）
  final ym = RegExp(r'(?<!\d)(19\d{2}|20\d{2})(?!\d)').firstMatch(all);
  final year = _toInt(ym?.group(1));

  // 标题：取名字主体，砍掉画质、年份及其后的一切
  var t = name;
  final cutAt = [
    t.indexOf(RegExp(r'(?<!\d)(19\d{2}|20\d{2})(?!\d)')),
  ].where((e) => e > 0).toList();
  if (cutAt.isNotEmpty) t = t.substring(0, cutAt.first);

  t = t.replaceAll(_junk, ' ');
  t = t.replaceAll(RegExp(r'[._\-–]+'), ' ');
  t = t.replaceAll(RegExp(r'\s{2,}'), ' ').trim();
  // 去掉结尾的季集残留（Dart 的 RegExp 不支持内联 (?i)，用 caseSensitive: false）
  t = t
      .replaceAll(
        RegExp(r'\bs\d{1,2}(e\d{1,4})?$', caseSensitive: false),
        '',
      )
      .trim();
  t = t.replaceAll(RegExp(r'第\s*\d{1,4}\s*[集话話期]$'), '').trim();
  if (t.isEmpty) t = rawName;

  final isTv = episode != null || season != null;
  return ParsedName(
    title: t,
    year: year,
    season: season,
    episode: episode,
    isTv: isTv,
  );
}

int? _cnNum(String s) {
  const map = {
    '一': 1, '二': 2, '三': 3, '四': 4, '五': 5,
    '六': 6, '七': 7, '八': 8, '九': 9, '十': 10,
  };
  if (s.length == 1) return map[s];
  if (s.startsWith('十')) return 10 + (map[s.substring(1)] ?? 0);
  final i = s.indexOf('十');
  if (i > 0) return (map[s[0]] ?? 0) * 10 + (map[s.substring(i + 1)] ?? 0);
  return null;
}
