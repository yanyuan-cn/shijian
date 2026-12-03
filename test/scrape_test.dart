import 'package:flutter_test/flutter_test.dart';
import 'package:shijian/core/scrape.dart';

void main() {
  test('剧集文件名：抽出季与集', () {
    final p = parseMediaName('三体.S01E05.2160p.WEB-DL.mp4');
    expect(p.isTv, isTrue);
    expect(p.season, 1);
    expect(p.episode, 5);
    expect(p.title.contains('三体'), isTrue);
  });

  test('电影文件名：抽年份、去掉画质标签', () {
    final p = parseMediaName('漫长的告别.2022.1080p.BluRay.mkv');
    expect(p.isTv, isFalse);
    expect(p.year, 2022);
    expect(p.title.contains('漫长的告别'), isTrue);
    expect(p.title.toLowerCase().contains('1080p'), isFalse);
  });

  test('中文集数写法', () {
    final p = parseMediaName('漫长的季节 第3集.mp4');
    expect(p.episode, 3);
    expect(p.isTv, isTrue);
  });

  test('任何奇怪文件名都不抛异常', () {
    for (final n in <String>[
      'a.mp4',
      'S01E01.mp4',
      '2023.mp4',
      '(2023).mkv',
      '三体 S01E01 120帧.mp4',
      '***.mp4',
    ]) {
      expect(() => parseMediaName(n), returnsNormally);
    }
  });
}
