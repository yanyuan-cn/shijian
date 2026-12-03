/// ISBN 标准化：去横线/空格、10 ↔ 13 位互转、校验位校验。
library;

class Isbn {
  /// 归一化成纯数字（保留可能的 X），去掉所有分隔符。
  static String clean(String raw) =>
      raw.replaceAll(RegExp(r'[^0-9Xx]'), '').toUpperCase();

  /// 是否像一个 ISBN（10 或 13 位且校验位正确）。
  static bool isValid(String raw) {
    final s = clean(raw);
    if (s.length == 10) return _valid10(s);
    if (s.length == 13) return _valid13(s);
    return false;
  }

  /// 统一成 13 位（10 位补 978 前缀并重算校验位）。
  static String? to13(String raw) {
    final s = clean(raw);
    if (s.length == 13) return _valid13(s) ? s : null;
    if (s.length != 10 || !_valid10(s)) return null;
    final body = '978${s.substring(0, 9)}';
    return body + _check13(body);
  }

  static bool _valid10(String s) {
    var sum = 0;
    for (var i = 0; i < 10; i++) {
      final c = s[i];
      final v = c == 'X' ? 10 : int.tryParse(c);
      if (v == null) return false;
      sum += v * (10 - i);
    }
    return sum % 11 == 0;
  }

  static bool _valid13(String s) {
    var sum = 0;
    for (var i = 0; i < 13; i++) {
      final v = int.tryParse(s[i]);
      if (v == null) return false;
      sum += v * (i.isEven ? 1 : 3);
    }
    return sum % 10 == 0;
  }

  static String _check13(String body12) {
    var sum = 0;
    for (var i = 0; i < 12; i++) {
      sum += int.parse(body12[i]) * (i.isEven ? 1 : 3);
    }
    final d = (10 - sum % 10) % 10;
    return '$d';
  }
}
