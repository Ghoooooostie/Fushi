import 'package:fushi_engine/epub/epub_translation_targets.dart';
import 'package:test/test.dart';

void main() {
  group('extractChapterTranslationParagraphs', () {
    test('语义标签优先，正文归一化、去重并跳过太短片段', () {
      const String html = '''
<html><body>
  <p>第一段  正文</p>
  <p>第一段 正文</p>
  <p>…</p>
  <p>第二段\n\t内容</p>
  <blockquote>引用  段落</blockquote>
</body></html>''';
      final List<EpubTranslationParagraph> paragraphs =
          extractChapterTranslationParagraphs(html, chapterIndex: 3);
      expect(
        paragraphs.map((EpubTranslationParagraph p) => p.text).toList(),
        <String>['第一段  正文', '第二段\n\t内容', '引用  段落'],
      );
      expect(paragraphs.first.id, 'pf-3-1');
      expect(normalizeTranslationParagraphKey('第二段\n\t内容'), '第二段 内容');
    });

    test('无语义标签时递归退化，只收最外层含直达文本的元素', () {
      const String html = '''
<html><body>
  <div class="wrap">
    <div>外层文字<span>内嵌</span></div>
  </div>
</body></html>''';
      final List<EpubTranslationParagraph> paragraphs =
          extractChapterTranslationParagraphs(html, chapterIndex: 1);
      expect(paragraphs, hasLength(1));
      expect(paragraphs.first.text, '外层文字内嵌');
    });

    test('ruby 的 rt 与阅读器 JS textContent 同口径计入正文', () {
      const String html = '<html><body><p>漢<rt>かん</rt>字</p></body></html>';
      final List<EpubTranslationParagraph> paragraphs =
          extractChapterTranslationParagraphs(html, chapterIndex: 0);
      expect(paragraphs.single.text, '漢かん字');
    });
  });
}
