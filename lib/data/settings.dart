/// 设备私有设置。存 shared_preferences，不进数据库、不同步。
///
/// 「不同步」是刻意的：字号、主题、翻页方式、代理地址只对这台设备有意义，
/// 推进同步会把手机的设置推给桌面端。
library;

import 'package:shared_preferences/shared_preferences.dart';

import '../core/ids.dart';

class Settings {
  Settings._();

  static late SharedPreferences _p;
  static bool _ready = false;

  /// Settings 是否已 init（golden 测试 / 纯 Dart 环境下为 false）。
  static bool get ready => _ready;

  static Future<void> init() async {
    if (_ready) return;
    _p = await SharedPreferences.getInstance();
    if ((_p.getString('deviceId') ?? '').isEmpty) {
      await _p.setString('deviceId', Ids.deviceId());
    }
    _ready = true;
  }

  static String get deviceId => _p.getString('deviceId') ?? '';

  // ---------- 数据源 ----------
  static String get tmdbKey => _p.getString('tmdbKey') ?? '';
  static set tmdbKey(String v) => _p.setString('tmdbKey', v.trim());

  /// Google Books API Key（可选）：匿名配额是 0，填了自己的 key 才有额度。
  static String get gbKey => _p.getString('gbKey') ?? '';
  static set gbKey(String v) => _p.setString('gbKey', v.trim());

  /// 万维易源（ShowAPI）的 appKey：ISBN 查询一级源，国内毫秒级。
  /// 默认就是用户自己申请的那个，可在「数据源与网络」里改。
  static String get showApiKey =>
      _p.getString('showApiKey') ?? 'e9aee45D9184488Cb370b23E74a88187';
  static set showApiKey(String v) => _p.setString('showApiKey', v.trim());

  /// 夸克网盘里放影视的目录（fid + 显示名）。
  static String get quarkRootFid => _p.getString('quarkRootFid') ?? '0';
  static set quarkRootFid(String v) => _p.setString('quarkRootFid', v);
  static String get quarkRootName => _p.getString('quarkRootName') ?? '根目录';
  static set quarkRootName(String v) => _p.setString('quarkRootName', v);

  static String get omdbKey => _p.getString('omdbKey') ?? '';
  static set omdbKey(String v) => _p.setString('omdbKey', v.trim());

  /// 网络出口，两种写法自动识别：
  ///  · 代理：`host:port`、`http://host:port`、`socks5://host:port`（带端口即代理）
  ///  · 中转：`https://xxx.workers.dev`（不带端口即中转，请求改写成 `?url=<原始地址>`）
  static String get proxy => _p.getString('proxy') ?? '';
  static set proxy(String v) => _p.setString('proxy', v.trim());

  /// 首次启动时预置中转地址（用户的 Cloudflare Worker，国内可直连）。
  /// 只写一次：之后用户在设置里清空/改掉都不会被覆盖。
  static void seedDefaultProxy() {
    if (_p.containsKey('proxySeeded')) return;
    if ((_p.getString('proxy') ?? '').isEmpty) {
      _p.setString('proxy', 'https://meta.shijian.bond');
    }
    _p.setBool('proxySeeded', true);
  }

  static bool get proxyOnlyMeta =>
      _p.getBool('proxyOnlyMeta') ?? false; // 只给数据源用，不代理图片下载
  static set proxyOnlyMeta(bool v) => _p.setBool('proxyOnlyMeta', v);

  static bool get autoMatch => _p.getBool('autoMatch') ?? true;
  static set autoMatch(bool v) => _p.setBool('autoMatch', v);

  // ---------- 影视刮削（引擎 v3）----------
  static bool get scrapePreferTmdb => _p.getBool('scrapePreferTmdb') ?? true;
  static set scrapePreferTmdb(bool v) => _p.setBool('scrapePreferTmdb', v);
  static bool get scrapeAuto => _p.getBool('scrapeAuto') ?? true;
  static set scrapeAuto(bool v) => _p.setBool('scrapeAuto', v);
  static bool get scrapeDouban => _p.getBool('scrapeDouban') ?? true;
  static set scrapeDouban(bool v) => _p.setBool('scrapeDouban', v);
  static bool get scrapeMaoyan => _p.getBool('scrapeMaoyan') ?? true;
  static set scrapeMaoyan(bool v) => _p.setBool('scrapeMaoyan', v);
  static bool get scrapeWmdb => _p.getBool('scrapeWmdb') ?? true;
  static set scrapeWmdb(bool v) => _p.setBool('scrapeWmdb', v);

  /// TMDB 接口/图片地址（国内直连不稳时可换成可用的镜像）。
  static String get tmdbApiBase =>
      _p.getString('tmdbApiBase') ?? 'https://api.themoviedb.org/3';
  static set tmdbApiBase(String v) => _p.setString('tmdbApiBase', v.trim());
  static String get tmdbImageBase =>
      _p.getString('tmdbImageBase') ?? 'https://image.tmdb.org/t/p/w500';
  static set tmdbImageBase(String v) =>
      _p.setString('tmdbImageBase', v.trim());

  // ---------- 播放器 ----------
  /// 默认清晰度：auto / original / 4k / 2k / super / high / normal / low
  static String get playerQuality =>
      _p.getString('playerQuality') ?? 'auto';
  static set playerQuality(String v) => _p.setString('playerQuality', v);
  static bool get playerOnlineSub => _p.getBool('playerOnlineSub') ?? true;
  static set playerOnlineSub(bool v) => _p.setBool('playerOnlineSub', v);

  // ---------- 图集分类 ----------
  /// 用户建过的分类名（图片的 cat 仍是自由文本，这份只是用来让空分类也留得住）。
  static List<String> get picCats =>
      (_p.getStringList('picCats') ?? const <String>[]).toList();
  static Future<void> setPicCats(List<String> v) =>
      _p.setStringList('picCats', v);

  // ---------- 阅读器（设备私有）----------
  static String get readerTheme => _p.getString('readerTheme') ?? 'sepia';
  static set readerTheme(String v) => _p.setString('readerTheme', v);

  static double get readerFontSize => _p.getDouble('readerFontSize') ?? 18;
  static set readerFontSize(double v) => _p.setDouble('readerFontSize', v);

  static double get readerLineHeight => _p.getDouble('readerLineHeight') ?? 1.75;
  static set readerLineHeight(double v) =>
      _p.setDouble('readerLineHeight', v);

  /// page = 左右翻页，scroll = 上下滚动
  static String get readerTurn => _p.getString('readerTurn') ?? 'page';
  static set readerTurn(String v) => _p.setString('readerTurn', v);

  // ---------- 更新 ----------
  /// GitHub 仓库 owner/name。应用内更新查的是它的 latest release。
  static String get updateRepo =>
      _p.getString('updateRepo') ?? 'yanyuan-cn/shijian';
  static set updateRepo(String v) => _p.setString('updateRepo', v.trim());

  static String get updateChannel =>
      _p.getString('updateChannel') ?? 'github'; // github / manifest
  static set updateChannel(String v) => _p.setString('updateChannel', v);

  static bool get checkUpdateOnStart =>
      _p.getBool('checkUpdateOnStart') ?? true;
  static set checkUpdateOnStart(bool v) =>
      _p.setBool('checkUpdateOnStart', v);

  static String get skippedVersion => _p.getString('skippedVersion') ?? '';
  static set skippedVersion(String v) => _p.setString('skippedVersion', v);

  static int get lastBackupAt => _p.getInt('lastBackupAt') ?? 0;
  static set lastBackupAt(int v) => _p.setInt('lastBackupAt', v);

  // ---------- 通用 ----------
  static String? getString(String k) => _p.getString(k);
  static Future<void> setString(String k, String v) => _p.setString(k, v);
  static bool? getBool(String k) => _p.getBool(k);
  static Future<void> setBool(String k, bool v) => _p.setBool(k, v);
  static int? getInt(String k) => _p.getInt(k);
  static Future<void> setInt(String k, int v) => _p.setInt(k, v);
  static double? getDouble(String k) => _p.getDouble(k);
  static Future<void> setDouble(String k, double v) => _p.setDouble(k, v);
  static Future<void> remove(String k) => _p.remove(k);
}
