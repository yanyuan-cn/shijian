import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/scrape.dart';
import 'quark.dart';

/// 网盘资源索引：把夸克某个目录（含一层子目录）里的视频文件扫一遍，
/// 按「解析出来的标题」建索引，用来看某个影视有没有资源、能不能播。
///
/// 索引落成一个 json 文件，不改数据库结构。
class CloudIndex {
  CloudIndex._();

  static Map<String, List<CloudEntry>> _byTitle = {};
  static int _scannedAt = 0;
  static String _rootName = '';

  static List<CloudEntry> get all =>
      _byTitle.values.expand((e) => e).toList(growable: false);

  static int get count => all.length;
  static int get scannedAt => _scannedAt;
  static String get rootName => _rootName;

  static Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File(p.join(dir.path, 'cloud_index.json'));
  }

  static Future<void> load() async {
    try {
      final f = await _file();
      if (!await f.exists()) return;
      final raw = jsonDecode(await f.readAsString());
      if (raw is! Map) return;
      _scannedAt = (raw['at'] as num?)?.toInt() ?? 0;
      _rootName = '${raw['root'] ?? ''}';
      final items = (raw['items'] as List?) ?? const [];
      final map = <String, List<CloudEntry>>{};
      for (final e in items) {
        if (e is! Map) continue;
        final entry = CloudEntry(
          fid: '${e['fid']}',
          name: '${e['name']}',
          title: '${e['title']}',
          isTv: e['tv'] == true,
          size: (e['size'] as num?)?.toInt() ?? 0,
          year: (e['year'] as num?)?.toInt(),
          season: (e['season'] as num?)?.toInt(),
          episode: (e['episode'] as num?)?.toInt(),
          dirName: e['dir'] == null ? null : '${e['dir']}',
          dirTitle: e['dirTitle'] == null ? null : '${e['dirTitle']}',
        );
        map.putIfAbsent(entry.key, () => <CloudEntry>[]).add(entry);
      }
      _byTitle = map;
    } catch (_) {
      // 索引坏了就当空的，不影响主流程
    }
  }

  static Future<void> _save() async {
    final f = await _file();
    await f.writeAsString(jsonEncode({
      'at': _scannedAt,
      'root': _rootName,
      'items': all.map((e) => e.toJson()).toList(),
    }));
  }

  /// 扫描指定目录。depth 控制递归层数（1 = 根 + 一层子目录）。
  static Future<int> scan(String rootFid,
      {String? rootLabel, int depth = 1}) async {
    final found = <CloudEntry>[];
    final queue = <(String, int, String)>[(rootFid, 0, rootLabel ?? '')];
    final seen = <String>{};
    while (queue.isNotEmpty) {
      final item = queue.removeAt(0);
      if (!seen.add(item.$1)) continue;
      final dirName = item.$3;
      List<QuarkFile> list;
      try {
        list = await QuarkApi.list(item.$1);
      } catch (_) {
        continue;
      }
      for (final f in list) {
        if (f.isDir) {
          if (item.$2 < depth) queue.add((f.fid, item.$2 + 1, f.name));
          continue;
        }
        if (!_isVideo(f.name)) continue;
        // 单个文件名解析失败不能拖垮整次扫描
        ParsedName parsed;
        try {
          parsed = parseMediaName(f.name);
        } catch (_) {
          parsed = ParsedName(title: f.name, isTv: false);
        }
        // 有些资源文件名是 01.mkv / 正片.mkv 这种，看不出是哪部片；
        // 这时用上一级文件夹名再解析一次，作为兜底标题与匹配依据。
        String? dirTitle;
        if (dirName.isNotEmpty) {
          try {
            final d = parseMediaName(dirName);
            dirTitle = d.title.isNotEmpty ? d.title : dirName;
          } catch (_) {
            dirTitle = dirName;
          }
        }
        final fileTitle = parsed.title;
        final looksJunk = fileTitle.isEmpty ||
            fileTitle.length <= 3 ||
            RegExp(r'^(正片|视频|电影|movie|video|index|main|part)\d*$',
                    caseSensitive: false)
                .hasMatch(fileTitle);
        found.add(CloudEntry(
          fid: f.fid,
          name: f.name,
          title: looksJunk && (dirTitle ?? '').isNotEmpty ? dirTitle! : fileTitle,
          isTv: parsed.isTv,
          size: f.size,
          year: parsed.year,
          season: parsed.season,
          episode: parsed.episode,
          dirName: dirName.isEmpty ? null : dirName,
          dirTitle: dirTitle,
        ));
      }
    }
    final map = <String, List<CloudEntry>>{};
    for (final e in found) {
      map.putIfAbsent(e.key, () => <CloudEntry>[]).add(e);
    }
    for (final list in map.values) {
      list.sort((a, b) => (a.episode ?? 0).compareTo(b.episode ?? 0));
    }
    _byTitle = map;
    _rootName = rootLabel ?? _rootName;
    _scannedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await _save();
    return found.length;
  }

  static bool _isVideo(String name) => RegExp(
        r'\.(mp4|mkv|avi|mov|wmv|flv|ts|m2ts|rmvb|webm)$',
        caseSensitive: false,
      ).hasMatch(name);

  static String _norm(String s) => s
      .replaceAll(RegExp(r'[\s·・\-_:：，,。.（）()\[\]【】、]'), '')
      .toLowerCase();

  /// 给某个影片找资源：先精确标题，再「互相包含」兜底，最后用父文件夹名兜底。
  static List<CloudEntry> matchFor(String title,
      {int? year, int? season}) {
    final key = _norm(title);
    if (key.isEmpty) return const [];
    List<CloudEntry>? list = _byTitle[key];
    if (list == null) {
      for (final e in _byTitle.entries) {
        if (e.key.contains(key) || key.contains(e.key)) {
          list = e.value;
          break;
        }
      }
    }
    // 文件名看不出片名时，用父文件夹名匹配（用户明确要求的兜底）
    if (list == null) {
      for (final e in _byTitle.values) {
        final hit = e.any((f) {
          final dk = f.dirKey;
          return dk != null && (dk.contains(key) || key.contains(dk));
        });
        if (hit) {
          list = e;
          break;
        }
      }
    }
    if (list == null) return const [];
    var out = list;
    if (year != null) {
      final same = out.where((f) => f.year == null || f.year == year).toList();
      if (same.isNotEmpty) out = same;
    }
    if (season != null) {
      final same =
          out.where((f) => f.season == null || f.season == season).toList();
      if (same.isNotEmpty) out = same;
    }
    return out;
  }

  /// 按「作品」聚合：同一个文件夹下的多个视频算一部（文件夹=作品，文件=分集/版本）。
  /// 文件夹里只有一个视频也照样是一条。这样网盘页/海报墙看到的是一部片，而不是一堆散文件。
  static List<CloudWork> works() {
    final map = <String, List<CloudEntry>>{};
    for (final e in all) {
      final k = e.dirKey ?? e.key;
      map.putIfAbsent(k, () => <CloudEntry>[]).add(e);
    }
    final out = <CloudWork>[];
    for (final entry in map.entries) {
      final files = entry.value
        ..sort((a, b) => (a.episode ?? 0).compareTo(b.episode ?? 0));
      final first = files.first;
      out.add(CloudWork(
        key: entry.key,
        title: first.dirTitle ?? first.title,
        isTv: files.any((f) => f.isTv) || files.length > 1,
        year: first.year,
        season: first.season,
        dirName: first.dirName,
        files: files,
      ));
    }
    out.sort((a, b) => a.title.compareTo(b.title));
    return out;
  }

  /// 给某部作品找文件（按作品标题匹配，含父文件夹名兜底）。
  static CloudWork? workFor(String title, {int? year}) {
    final key = _norm(title);
    if (key.isEmpty) return null;
    for (final w in works()) {
      final wk = _norm(w.title);
      if (wk == key || wk.contains(key) || key.contains(wk)) {
        if (year == null || w.year == null || w.year == year) return w;
      }
    }
    return null;
  }

  /// 剧集：取「已看集数之后」的那一集，没有就回到第一集。
  static CloudEntry? nextEpisode(String title, int? season, int seenEps,
      {int? year}) {
    final list = matchFor(title, year: year, season: season);
    if (list.isEmpty) return null;
    final sorted = [...list]
      ..sort((a, b) => (a.episode ?? 0).compareTo(b.episode ?? 0));
    for (final e in sorted) {
      if ((e.episode ?? 0) > seenEps) return e;
    }
    return sorted.first;
  }
}

class CloudEntry {
  const CloudEntry({
    required this.fid,
    required this.name,
    required this.title,
    required this.isTv,
    required this.size,
    this.year,
    this.season,
    this.episode,
    this.dirName,
    this.dirTitle,
  });

  final String fid;
  final String name;
  final String title;
  final bool isTv;
  final int size;
  final int? year;
  final int? season;
  final int? episode;

  /// 上一级文件夹名（有些资源文件名是乱码/编号，只有文件夹名能看出是哪部片）。
  final String? dirName;

  /// 用文件夹名解析出来的标题（没有就用 dirName 原文）。
  final String? dirTitle;

  String get key => _normLike(title);

  /// 备用 key：用父文件夹名，供「文件名对不上但文件夹对得上」时匹配。
  String? get dirKey {
    final d = dirTitle;
    if (d == null || d.isEmpty) return null;
    return _normLike(d);
  }

  static String _normLike(String s) => s
      .replaceAll(RegExp(r'[\s·・\-_:：，,。.（）()\[\]【】、]'), '')
      .toLowerCase();

  Map<String, dynamic> toJson() => {
        'fid': fid,
        'name': name,
        'title': title,
        'year': year,
        'season': season,
        'episode': episode,
        'tv': isTv,
        'size': size,
        'dir': dirName,
        'dirTitle': dirTitle,
      };
}

/// 一部「作品」：一个网盘文件夹（或一个孤立视频）。
class CloudWork {
  CloudWork({
    required this.key,
    required this.title,
    required this.isTv,
    required this.files,
    this.year,
    this.season,
    this.dirName,
  });

  final String key;
  final String title;
  final bool isTv;
  final List<CloudEntry> files;
  final int? year;
  final int? season;
  final String? dirName;

  int get totalSize => files.fold(0, (s, f) => s + f.size);

  /// 文件夹里就一个视频，直接播它；多个就按集号排。
  CloudEntry get first => files.first;
}
