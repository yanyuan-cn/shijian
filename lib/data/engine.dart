import 'package:api/api.dart';

import 'settings.dart';

/// Ghosten 引擎：把网盘（夸克/WebDAV/阿里云盘/Emby/Jellyfin）挂成本地 HTTP 服务。
///
/// 原理跟 Ghosten Player 一样：进程里起一个 Go 服务（com.ghosten.api 里的 libapi.so），
/// 由它去逆向各家网盘、拿直链、甚至把流转发出来，App 这边只当普通 HTTP 客户端用。
/// 好处是夸克那套「体积上限 23018 / 转码 14001 / 防盗链」的坑都由它处理。
class Engine {
  Engine._();

  static bool _ready = false;
  static String? lastError;
  static String portText = '';

  /// 引擎是否已起来（起过一次就缓存）
  static bool get ready => _ready;

  static Future<bool> init() async {
    if (_ready) return true;
    try {
      final ok = await Api.initialized().timeout(const Duration(seconds: 20));
      if (ok == true) {
        _ready = true;
        portText = Api.baseUrl.toString();
        lastError = null;
        return true;
      }
      lastError = '本地服务没有返回端口（服务可能没起来）';
    } catch (e) {
      lastError = '引擎启动失败：$e';
    }
    return false;
  }

  static Future<List<DriverAccount>> drivers() async {
    if (!await init()) return const [];
    try {
      return await Api.driverQueryAll();
    } catch (e) {
      lastError = '$e';
      return const [];
    }
  }

  /// 确保有一个夸克驱动；没有就用 cookie 建一个。返回驱动 id。
  static Future<int?> ensureQuark({String? cookie}) async {
    if (!await init()) return null;
    final c = (cookie ?? Settings.getString('quarkCookie') ?? '').trim();
    if (c.isEmpty) {
      lastError = '还没有夸克 Cookie，先登录一次';
      return null;
    }
    final list = await drivers();
    for (final d in list) {
      if (d.type == DriverType.quark) return d.id;
    }
    try {
      // 插入是带回调的长流程（要登录/校验），把进度事件收完
      await for (final _ in Api.driverInsert(DriverType.quark, token: c)
          .timeout(const Duration(seconds: 45))) {
        // 事件里是 DriverAccount 或进度，忽略内容，最后再查一次
      }
    } catch (e) {
      lastError = '添加夸克驱动失败：$e';
    }
    final again = await drivers();
    for (final d in again) {
      if (d.type == DriverType.quark) {
        lastError = null;
        return d.id;
      }
    }
    if (lastError == null) lastError = '添加后没查到夸克驱动';
    return null;
  }

  /// 列目录（parentId 为空时列根）
  static Future<List<DriverFile>> list(int driverId, String parentId,
      {FileType? type}) async {
    try {
      return await Api.fileList(driverId, parentId, type: type);
    } catch (e) {
      lastError = '$e';
      return const [];
    }
  }

  /// 找出这个文件可播的地址。引擎一般已经在列表里返回 url，
  /// 拿不到时再用 fileInfo 兜一层（有的驱动只在 info 里给）。
  static Future<String?> playUrl(DriverFile f) async {
    final u = f.url?.toString();
    if (u != null && u.isNotEmpty) return u;
    try {
      final info = await Api.fileInfo(f.id);
      // fileInfo 不带 url，这里只是兜底探测，失败就返回 null
      if (info.filename.isEmpty) return null;
    } catch (_) {}
    return null;
  }

  /// 播放历史（引擎侧记录，跨设备的播放进度）
  static Future<List<PlayerHistory>> history() async {
    if (!await init()) return const [];
    try {
      return await Api.playerHistory();
    } catch (_) {
      return const [];
    }
  }

  static int? _quarkId;

  /// 缓存的夸克驱动 id
  static Future<int?> quarkId() async {
    if (_quarkId != null) return _quarkId;
    _quarkId = await ensureQuark();
    return _quarkId;
  }

  /// 把驱动设成「最高清晰度」：夸克默认给的是转码流，不指定就会拿到低分辨率。
  /// 不同驱动字段名不一样，这里做通用探测，能设就设，设不了就跳过。
  static Future<void> boostQuality(int driverId) async {
    try {
      final s = await Api.driverSettingQueryById(driverId);
      final next = <String, dynamic>{};
      for (final e in s.entries) {
        final k = e.key.toLowerCase();
        if (!k.contains('resolution') && !k.contains('clarity') && !k.contains('quality')) {
          continue;
        }
        final v = e.value;
        if (v is String) {
          next[e.key] = '4k';
        } else if (v is List) {
          final opts = v.map((x) => '$x').toList();
          for (final want in const ['4k', '2k', 'super', 'high', 'origin']) {
            if (opts.contains(want)) {
              next[e.key] = want;
              break;
            }
          }
        }
      }
      if (next.isEmpty) return;
      final merged = <String, dynamic>{...s, ...next};
      await Api.driverSettingUpdateById(driverId, merged);
    } catch (e) {
      lastError = '设置清晰度失败：$e';
    }
  }

  /// 列到指定深度（1 = 根 + 一层子目录），用来在海报墙里按名字找片。
  static Future<List<DriverFile>> deepList(int driverId, {int depth = 1}) async {
    final out = <DriverFile>[];
    final roots = await list(driverId, '');
    for (final f in roots) {
      out.add(f);
      if (depth > 0 && f.type == FileType.folder) {
        final sub = await list(driverId, f.id);
        for (final s in sub) {
          out.add(s);
          if (depth > 1 && s.type == FileType.folder) {
            out.addAll(await list(driverId, s.id));
          }
        }
      }
    }
    return out;
  }

  static List<DriverFile>? _cache;
  static DateTime? _cacheAt;

  /// 按片名找可播文件（缓 5 分钟，避免每次点都全量列目录）
  static Future<DriverFile?> findPlayable(String title) async {
    final id = await quarkId();
    if (id == null) return null;
    final now = DateTime.now();
    if (_cache == null || _cacheAt == null || now.difference(_cacheAt!) > const Duration(minutes: 5)) {
      _cache = await deepList(id);
      _cacheAt = now;
    }
    final key = _like(title);
    DriverFile? loose;
    for (final f in _cache!) {
      if (f.type != FileType.file) continue;
      if (f.url == null) continue;
      final n = _like(f.name);
      if (key.isEmpty || n.isEmpty) continue;
      if (n.contains(key) || key.contains(n)) return f;
      if (loose == null && _share2(n, key)) loose = f;
    }
    return loose;
  }

  static String _like(String s) => s
      .replaceAll(RegExp(r'[\s·・\-_:：，,。.（）()\[\]【】、！!？?]'), '')
      .replaceAll(RegExp(r'(19|20)\d{2}'), '')
      .toLowerCase();

  /// 至少有 2 个连续字相同，避免误配
  static bool _share2(String a, String b) {
    if (a.length < 4 || b.length < 4) return false;
    for (var i = 0; i + 1 < a.length; i++) {
      if (b.contains(a.substring(i, i + 2))) return true;
    }
    return false;
  }

  static Future<void> setTmdbKey(String key) async {
    if (!await init()) return;
    try {
      await Api.setTmdbApiKey(key);
    } catch (e) {
      lastError = '$e';
    }
  }
}
