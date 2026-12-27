import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/reader/reader_translation_scripts.dart';

/// BUG-3370：阅读器把句子包进 <SPAN class="fushi-senten"> 做逐句音频高亮后，
/// 段落从 <P>文本</P> 变成 <P><SPAN>文本</SPAN></P>。原收集循环用 `hasOwnText(el)`
/// 作闸门，只认「直接文本子节点」，于是 `hasOwnText(P)` 返回 false 把整段跳过，
/// 表现为「滚动/高亮后翻译停止」。本测试钉死修复：循环必须以整体 textContent 非空
/// 为闸门，且函数体内不得再以 `hasOwnText(el)` 跳过候选。
void main() {
  test('collectVisibleTargets 不再因段落文本被 SPAN 包裹而跳过', () {
    const js = kTranslationJs;

    final fnStart = js.indexOf('collectVisibleTargets: function');
    expect(fnStart, isNot(equals(-1)), reason: '源码应存在 collectVisibleTargets');

    // 1) 修复后的闸门必须存在：以整体 textContent 非空为判据。
    const String newGate = "if (!(el.textContent || '').trim()) continue;";
    expect(js, contains(newGate),
        reason: '收集循环必须以整体 textContent 非空为闸门，而非 hasOwnText');

    // 2) 该闸门位于 collectVisibleTargets 函数体内。
    final gateIdx = js.indexOf(newGate);
    expect(gateIdx, greaterThan(fnStart),
        reason: 'textContent 闸门应位于 collectVisibleTargets 内');

    // 3) collectVisibleTargets 函数体内不得再用 `hasOwnText(el)` 作跳过闸门
    //    （hasOwnText 仍保留给 candidates() 退化分支，仅循环里必须去掉）。
    final fnBody = js.substring(fnStart, gateIdx);
    expect(fnBody, isNot(contains('hasOwnText(el)')),
        reason: 'collectVisibleTargets 内不应以 hasOwnText(el) 跳过候选');
  });

  test('译文块不参与查词 / 拖选，且自带长按重译与双击强调', () {
    const js = kTranslationJs;
    final String selectionJs = File(
      'lib/src/reader/reader_selection_scripts.dart',
    ).readAsStringSync();

    // 1) 查词与长按拖选都必须绕开译文块。
    expect(selectionJs, contains("hitEl.closest('.fushi-reader-translation')"));
    expect(selectionJs, contains('.fushi-reader-translation'));
    expect(
      selectionJs,
      contains(
        '[data-fushi-sel-handle], .fushi-reader-translation',
      ),
      reason: '长按拖选的排除选择器应包含译文块',
    );

    // 2) 译文块手势：长按回传源正文，双击切强调态。
    expect(js, contains("'onTranslationLongPress'"));
    expect(js, contains('block.classList.toggle(EMPHASIS_CLASS)'));
    expect(js, contains('color: inherit;'));
    expect(js, contains('opacity: 1;'));
    expect(js, contains('hookGestures();'));

    // 3) 重译替换入口必须允许覆盖已回填译文并同步本地缓存。
    expect(js, contains('replaceTranslationByText: function(key, text)'));
    expect(js, contains('cacheMap[key] = text;'));
    expect(
      ReaderTranslationScripts.replaceTranslationByTextInvocation('原文', '新译'),
      contains('replaceTranslationByText("原文", "新译")'),
    );
  });
}
