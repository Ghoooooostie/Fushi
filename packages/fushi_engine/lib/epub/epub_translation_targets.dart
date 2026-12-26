/// 从章节 XHTML 里抽出与阅读器 WebView 侧**同一口径**的待译段落。
///
/// 章节预取不可能把后两章加载进可视 WebView，只能在 Dart 侧解析磁盘上的
/// XHTML。若这里的选段规则或正文归一化与 `kTranslationJs` 的
/// `candidates()` / `collectVisibleTargets()` 不一致，预取出来的译文 key
/// 就跟阅读时收集到的 key 对不上，用户翻过去仍要重译——预取等于白做。
///
/// 因此本实现逐条对齐 JS 侧：
///  1. 先取语义块（p / li / dd / dt / blockquote / td / h1~h6）；
///  2. 一个也没有时递归退化，只收「自身含直达文本且祖先都不含直达文本」的最外层元素；
///  3. 正文取 `element.text`（等价于 JS `textContent`），`trim()` 后丢弃长度 < 2 的片段；
///  4. 归一化 key 为 `trim().replaceAll(RegExp(r'\s+'), ' ')`，与协调层一致。
library;

import 'package:fushi_engine/epub/epub_book.dart';
import 'package:html/dom.dart' as html_dom;

/// 一个预取段落。[id] 是合成身份，只进协调层队列、不回填 DOM。
class EpubTranslationParagraph {
  const EpubTranslationParagraph({required this.id, required this.text});

  final String id;
  final String text;
}

/// 与 `ReaderTranslationCoordinator.cacheKeyFor` 保持同一归一化口径。
String normalizeTranslationParagraphKey(String text) =>
    text.trim().replaceAll(RegExp(r'\s+'), ' ');

/// 解析 [html] 并抽出可供后台预译的段落列表。
///
/// [chapterIndex] 只用于合成不冲突的段落 id（`pf-<chapter>-<seq>`）。
List<EpubTranslationParagraph> extractChapterTranslationParagraphs(
  String html, {
  required int chapterIndex,
}) {
  final html_dom.Document doc = EpubBook.parseChapterHtml(html);
  final html_dom.Element? scope = doc.body;
  if (scope == null) return const <EpubTranslationParagraph>[];

  final List<html_dom.Element> candidates = _candidates(scope);
  final Set<String> seen = <String>{};
  final List<EpubTranslationParagraph> out = <EpubTranslationParagraph>[];
  int seq = 0;
  for (final html_dom.Element el in candidates) {
    final String text = el.text.trim();
    if (text.length < 2) continue;
    final String key = normalizeTranslationParagraphKey(text);
    if (!seen.add(key)) continue;
    seq++;
    out.add(EpubTranslationParagraph(id: 'pf-$chapterIndex-$seq', text: text));
  }
  return out;
}

List<html_dom.Element> _candidates(html_dom.Element scope) {
  const String semanticSelector =
      'p, li, dd, dt, blockquote, td, h1, h2, h3, h4, h5, h6';
  final List<html_dom.Element> semantic = scope
      .querySelectorAll(semanticSelector)
      .toList();
  if (semantic.isNotEmpty) return semantic;

  final List<html_dom.Element> out = <html_dom.Element>[];
  for (final html_dom.Element el in scope.querySelectorAll('*')) {
    if (_kNonContentTags.contains(el.localName)) continue;
    if (!_hasOwnText(el)) continue;
    html_dom.Element? parent = el.parent;
    bool nested = false;
    while (parent != null && parent != scope) {
      if (_hasOwnText(parent)) {
        nested = true;
        break;
      }
      parent = parent.parent;
    }
    if (!nested) out.add(el);
  }
  return out;
}

const Set<String> _kNonContentTags = <String>{
  'script',
  'style',
  'head',
  'title',
  'meta',
  'link',
};

bool _hasOwnText(html_dom.Node node) {
  for (final html_dom.Node child in node.nodes) {
    if (child is html_dom.Text && child.text.trim().isNotEmpty) return true;
  }
  return false;
}
