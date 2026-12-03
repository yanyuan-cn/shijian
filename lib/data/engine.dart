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

  static Future<void> setTmdbKey(String key) async {
    if (!await init()) return;
    try {
      await Api.setTmdbApiKey(key);
    } catch (e) {
      lastError = '$e';
    }
  }
}
