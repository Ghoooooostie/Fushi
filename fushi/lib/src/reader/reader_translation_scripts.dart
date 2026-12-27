/// 阅读器「整段对照翻译」在 WebView 侧的**唯一** JS 源。
///
/// ## 形态约束：必须零插值静态化
///
/// BUG-1140 第二阶段的核心纪律：会随导航 / 设置变化的值**不得**插值进脚本源码，
/// 否则每次跨章都是一份全新字符串，WebView 的 JS 引擎得从零解析编译（`evaluateJavascript`
/// 没有 V8 code cache，实测 `evalSetupScript` 中位数 24ms 的固定开销）。所以这里整份是
/// `const`，运行期参数一律经 `install(C)` / `updateLive(patch)` 下发。守卫见
/// `test/reader/reader_engine_static_source_guard_test.dart`。
///
/// ## 译文样式为什么用 CSS 变量而不是内联 style
///
/// 用户要能调**文字颜色**与**不透明度**，且改完要**立刻生效**。若把颜色写进每个译文节点
/// 的 `style` 属性，改一次设置就得遍历全部已插节点重写一遍（几百节点 × 每次滚动都要重来）。
/// 这里把两个值写成 `documentElement` 上的 `--fushi-translation-color` /
/// `--fushi-translation-opacity`，节点只用 `var()` 引用它们：改设置只需覆盖这两个变量，
/// 一次赋值、全篇生效，且**不碰已插入的 DOM**（已算好的排版不会跳动）。
///
/// ## 段落身份
///
/// 译文段落靠 `data-fushi-translation-id` 找回插入位置。这个 id 只在**一次文档生命周期**
/// 内稳定（重排 / 换章后 DOM 重建），所以它只用于回填定位；跨章节的去重与缓存按
/// **段落正文**做 key，放在 Dart 协调层（[ReaderTranslationCoordinator]）。
library;

import 'dart:convert';

/// 定义 `window.fushiTranslation`（幂等）：收集可见段落、回填译文、切换显隐、热更样式。
const String kTranslationJs = r"""
if (!window.fushiTranslation) {
  window.fushiTranslation = (function() {
    var ID_ATTR = 'data-fushi-translation-id';
    var DONE_ATTR = 'data-fushi-translation-done';
    var FOR_ATTR = 'data-fushi-translation-for';
    var BLOCK_CLASS = 'fushi-reader-translation';
    var HIDDEN_CLASS = 'fushi-translation-hidden';
    var EMPHASIS_CLASS = 'fushi-translation-emphasized';
    var STYLE_ID = 'fushi-translation-style';
    var seq = 0;
    // 已落盘的译文缓存：一次注入 WebView，滚动时由页面本地即时回填，
    // 不再每屏都等 Dart 350ms 防抖 + 跨桥往返（用户读得比回填快）。
    var cacheMap = Object.create(null);
    var scrollHooked = false;
    var gesturesHooked = false;
    var pendingCandidates = null;
    var pendingCursor = 0;

    // ── 内联样式表：自包含 ──────────────────────────────────────────
    // 单独注入一段 <style>，是为了不侵入阅读器主样式表的生成管线（它按 Markdown
    // key 组织、带 <!locale> 替换，且每次设置变更都整体重算）。翻译模块自带样式，
    // 增删功能都不会在那里留下 orphan 分支。
    function ensureStyle() {
      if (document.getElementById(STYLE_ID)) return;
      var el = document.createElement('style');
      el.id = STYLE_ID;
      el.textContent = [
        '.' + BLOCK_CLASS + ' {',
        '  color: var(--fushi-translation-color, #8A8F98);',
        '  opacity: var(--fushi-translation-opacity, 0.85);',
        '  margin: 0.35em 0 0.6em;',
        '  padding-left: 0.6em;',
        '  border-left: 2px solid currentColor;',
        '  font-size: 0.92em;',
        '  line-height: 1.45;',
        '  word-break: normal;',
        '  overflow-wrap: anywhere;',
        '}',
        // 竖排书写模式（日文小说常态）下左边框会变成一堵墙：换成右边框，
        // 与 vertical-rl 的阅读方向一致。
        '[dir="rtl"] .' + BLOCK_CLASS + ', .fushi-vertical .' + BLOCK_CLASS + ' {',
        '  border-left: none;',
        '  border-right: 2px solid currentColor;',
        '  padding-left: 0;',
        '  padding-right: 0.6em;',
        '}',
        'body.' + HIDDEN_CLASS + ' .' + BLOCK_CLASS + ' { display: none !important; }',
        // 双击译文块后的强调态：与原文同色、100% 不透明，完整显示（不再受全局
        // translationOpacity / translationColor 影响）。只挂在用户双击的那一段上。
        '.' + BLOCK_CLASS + '.' + EMPHASIS_CLASS + ' {',
        '  color: inherit;',
        '  opacity: 1;',
        '}'
      ].join('\n');
      document.head.appendChild(el);
    }

    function setVar(name, value) {
      document.documentElement.style.setProperty(name, value);
    }

    // ── 候选段落的选择 ──────────────────────────────────────────────
    // epub 是第三方 HTML：别人的书里段落可能是 <p>、<div>、<li>，甚至一堆 <span>。
    // 不能假设存在某个特定结构。策略是「语义标签优先，没有就退化」：
    //   1. 先取语义容器（p / li / dd / dt / blockquote / td / h1~h6）；
    //   2. 一个都没有，退化为「容器直属的那些**自身含非空文本子节点**的元素」——
    //      这样不会把整章外框（它没有直达文本）当成一段。
    function candidates(root) {
      var scope = root || document.body;
      if (!scope) return [];
      var semantic = scope.querySelectorAll(
        'p, li, dd, dt, blockquote, td, h1, h2, h3, h4, h5, h6'
      );
      if (semantic.length) {
        return Array.prototype.slice.call(semantic);
      }
      // 退化分支必须**递归**，且只收最外层那一个。
      //
      // 只看 scope.children 一层是不够的：日式小说 epub 大量用 <div> 分段并套多层
      // 容器（<body><div class="wrap"><div>正文…</div></div>），一层 filter 拿到的
      // 是外层 wrap——它没有直达文本 → 过滤后为空 → 整章扫到 0 段，界面上表现为
      // 「翻译开关开着却什么都没出现」（真机实测：raw=[]）。
      //
      // 只收最外层是为了不给每个 <span>/<ruby> 单独插一段译文：祖先里已经有人带
      // 直达文本的，就交给那个祖先。
      var all = scope.getElementsByTagName('*');
      var out = [];
      for (var i = 0; i < all.length; i++) {
        var el = all[i];
        if (!hasOwnText(el)) continue;
        var p = el.parentElement;
        var nested = false;
        while (p && p !== scope) {
          if (hasOwnText(p)) {
            nested = true;
            break;
          }
          p = p.parentElement;
        }
        if (!nested) out.push(el);
      }
      return out;
    }

    function hasOwnText(el) {
      var nodes = el.childNodes;
      for (var i = 0; i < nodes.length; i++) {
        var n = nodes[i];
        if (n.nodeType === 3 && (n.textContent || '').trim()) return true;
      }
      return false;
    }

    function ensureId(el) {
      var existing = el.getAttribute(ID_ATTR);
      if (existing) return existing;
      seq++;
      var id = 'ft-' + seq;
      el.setAttribute(ID_ATTR, id);
      return id;
    }

    // [ahead] = 前瞻窗口（px）：除可见区域外，再多收往下这么多像素内的段落。
    // 分页模式下 translateY 位移同样反映在 getBoundingClientRect 上，所以这个判定
    // 在两个 shell 里都成立。
    function inWindow(el, ahead) {
      var r = el.getBoundingClientRect();
      if (!r.height && !r.width) return false;
      return r.top < window.innerHeight + ahead && r.bottom > -ahead;
    }

    // 回填译文的单一实现：插源段落的下一个兄弟，绝不改源节点的 textContent。
    // 重译时保留用户此前双击设定的强调态，避免「换一个翻译」把强调态清掉。
    function applyTranslationToElement(el, id, text) {
      if (!el || !el.parentNode) return false; // 段落已被重排 / 换章带走
      var emphasized = false;
      var blocks = el.parentNode.children;
      for (var i = 0; i < blocks.length; i++) {
        var b = blocks[i];
        if (b.getAttribute(FOR_ATTR) === id) {
          emphasized = b.classList.contains(EMPHASIS_CLASS);
          b.parentNode.removeChild(b);
          break;
        }
      }
      var block = document.createElement('div');
      block.className = BLOCK_CLASS;
      if (emphasized) block.classList.add(EMPHASIS_CLASS);
      block.setAttribute(FOR_ATTR, id);
      block.textContent = text;
      if (el.nextSibling) {
        el.parentNode.insertBefore(block, el.nextSibling);
      } else {
        el.parentNode.appendChild(block);
      }
      el.setAttribute(DONE_ATTR, '1');
      return true;
    }

    function applyTranslationOne(id, text) {
      return applyTranslationToElement(
        document.querySelector('[' + ID_ATTR + '="' + id + '"]'), id, text);
    }

    function ensurePending() {
      if (!pendingCandidates) {
        pendingCandidates = candidates(document.body);
        pendingCursor = 0;
      }
      return pendingCandidates;
    }

    // 只回填当前视口内命中缓存的段落。候选列表按 DOM 顺序缓存并用单调游标推进：
    // 已回填过的段落直接跳过，翻到章末也不会每次 scroll 都重扫整章几百上千个节点。
    function applyVisibleFromCache(limit) {
      if (!cacheMap) return 0;
      var max = (typeof limit === 'number' && limit > 0) ? limit : 12;
      var list = ensurePending();
      var pending = [];
      for (var i = pendingCursor; i < list.length && pending.length < max; i++) {
        var el = list[i];
        if (el.getAttribute(DONE_ATTR)) {
          if (i === pendingCursor) pendingCursor = i + 1;
          continue;
        }
        if (!inWindow(el, 0)) continue;
        var text = (el.textContent || '').trim();
        if (text.length < 2) continue;
        var translated = cacheMap[text.replace(/\s+/g, ' ')];
        if (typeof translated !== 'string' || !translated) continue;
        pending.push({ el: el, translated: translated });
      }
      var total = pending.length;
      var cursor = 0;
      function step() {
        var end = Math.min(cursor + 6, pending.length);
        for (; cursor < end; cursor++) {
          var item = pending[cursor];
          applyTranslationToElement(item.el, ensureId(item.el), item.translated);
        }
        if (cursor < pending.length) requestAnimationFrame(step);
      }
      if (total > 0) {
        if (typeof requestAnimationFrame === 'function') {
          requestAnimationFrame(step);
        } else {
          step();
        }
      }
      return total;
    }

    // 滚动时页面本地即时回填：rAF 节流（最多每帧一次），零跨桥、零 350ms 防抖。
    function hookScroll() {
      if (scrollHooked) return;
      scrollHooked = true;
      var raf = 0;
      function onScroll() {
        if (raf) return;
        raf = requestAnimationFrame(function() {
          raf = 0;
          applyVisibleFromCache(12);
        });
      }
      window.addEventListener('scroll', onScroll, { passive: true, capture: true });
      document.addEventListener('scroll', onScroll, { passive: true, capture: true });
    }

    // ── 译文块专属手势（长按重译 / 双击强调） ─────────────────────────
    // 译文是源段落的兄弟节点，不属于原文：查词链路（fushiSelection / 拖选）
    // 必须完全绕开它，避免「点译文弹查词框」。这里再给译文块挂上自己的两条手势。
    var LONG_PRESS_MS = 450;
    var LONG_PRESS_SLOP = 12;

    function translationBlockAt(x, y) {
      var el = document.elementFromPoint(x, y);
      return el && el.closest ? el.closest('.' + BLOCK_CLASS) : null;
    }

    // 用译文块反查源段落的归一化正文（与 Dart 侧 cacheKeyFor 同口径）。
    // 重译必须送原文，绝不能把译文当输入再译一遍。
    function sourceOfBlock(block) {
      if (!block) return null;
      var id = block.getAttribute(FOR_ATTR);
      if (!id) return null;
      var src = document.querySelector('[' + ID_ATTR + '="' + id + '"]');
      if (!src) return null;
      var key = (src.textContent || '').trim().replace(/\s+/g, ' ');
      return key.length >= 2 ? { id: id, key: key } : null;
    }

    function hookGestures() {
      if (gesturesHooked) return;
      gesturesHooked = true;
      var lpTimer = null;
      var lpStartX = 0, lpStartY = 0;
      var lpBlock = null;
      var lpFired = false;

      function cancelLp() {
        if (lpTimer) { clearTimeout(lpTimer); lpTimer = null; }
        lpBlock = null;
        lpFired = false;
      }

      function armLongPress(block, x, y) {
        cancelLp();
        if (!block) return;
        lpBlock = block;
        lpStartX = x;
        lpStartY = y;
        lpTimer = setTimeout(function() {
          lpTimer = null;
          var info = sourceOfBlock(lpBlock);
          lpBlock = null;
          if (!info) return;
          // 长按已消费这次手势：紧随其后的 touchend / pointerup 不得再触发查词或翻页。
          lpFired = true;
          window.__fushiTranslationGestureActive = true;
          if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
            window.flutter_inappwebview.callHandler(
              'onTranslationLongPress', info.id, info.key);
          }
        }, LONG_PRESS_MS);
      }

      function moveTooFar(x, y) {
        var dx = x - lpStartX;
        var dy = y - lpStartY;
        return dx * dx + dy * dy > LONG_PRESS_SLOP * LONG_PRESS_SLOP;
      }

      document.addEventListener('touchstart', function(e) {
        window.__fushiTranslationGestureActive = false;
        cancelLp();
        if (!e.touches || e.touches.length !== 1) return;
        var t = e.touches[0];
        armLongPress(translationBlockAt(t.clientX, t.clientY), t.clientX, t.clientY);
      }, { passive: true, capture: true });

      document.addEventListener('touchmove', function(e) {
        if (lpFired) {
          // 长按触发后不再让这一指滚屏，避免松手前页面跑掉。
          if (e.cancelable) e.preventDefault();
          return;
        }
        if (!lpTimer || !e.touches || !e.touches.length) return;
        var t = e.touches[0];
        if (moveTooFar(t.clientX, t.clientY)) cancelLp();
      }, { passive: false, capture: true });

      document.addEventListener('touchend', function() {
        cancelLp();
        // 保留 __fushiTranslationGestureActive 直到下一次 touchstart，
        // 让兼容 pointerup / _gestureEnd 也能看到并退出。
      }, { passive: true, capture: true });

      document.addEventListener('touchcancel', function() {
        cancelLp();
      }, { passive: true, capture: true });

      document.addEventListener('mousedown', function(e) {
        window.__fushiTranslationGestureActive = false;
        if (e.button !== 0) return;
        armLongPress(translationBlockAt(e.clientX, e.clientY), e.clientX, e.clientY);
      }, { passive: true, capture: true });

      document.addEventListener('mousemove', function(e) {
        if (!lpTimer) return;
        if (moveTooFar(e.clientX, e.clientY)) cancelLp();
      }, { passive: true, capture: true });

      document.addEventListener('mouseup', function() {
        cancelLp();
      }, { passive: true, capture: true });

      // 双击译文块：切换「与原文同色 + 100% 不透明」的强调态。
      // capture + stopImmediatePropagation 抢在双击清原生选区的监听器之前，
      // 不触发查词、不产生框选。
      document.addEventListener('dblclick', function(e) {
        var block = translationBlockAt(e.clientX, e.clientY);
        if (!block) return;
        if (e.cancelable) e.preventDefault();
        if (e.stopImmediatePropagation) e.stopImmediatePropagation();
        block.classList.toggle(EMPHASIS_CLASS);
        window.__fushiTranslationGestureActive = true;
      }, { passive: false, capture: true });
    }

    return {
      // install(C)：per-nav 参数入口。C 取 __fushiReaderConfig（同 origin）。
      applyConfig: function(C) {
        ensureStyle();
        pendingCandidates = null;
        pendingCursor = 0;
        var cfg = C || {};
        var color = cfg.translationColor;
        var opacity = cfg.translationOpacity;
        if (typeof color === 'string' && color) {
          setVar('--fushi-translation-color', color);
        }
        if (opacity !== undefined && opacity !== null) {
          setVar('--fushi-translation-opacity', String(opacity));
        }
        // 显隐是 body 上的 class 而非逐节点改 style：切换是 O(1)，
        // 也天然对「译文还没回填完成」的段落生效（它们插入时就带着正确的显示态）。
        var visible = cfg.translationVisible !== false;
        if (document.body) {
          document.body.classList.toggle(HIDDEN_CLASS, !visible);
        }
        hookScroll();
        hookGestures();
        return true;
      },

      // 热更新：只放「运行期按值读取」的键，重install 不需要。
      applyStyle: function(patch) {
        var p = patch || {};
        if (p.translationColor !== undefined) {
          setVar('--fushi-translation-color', p.translationColor);
        }
        if (p.translationOpacity !== undefined) {
          setVar('--fushi-translation-opacity', String(p.translationOpacity));
        }
        if (p.translationVisible !== undefined && document.body) {
          document.body.classList.toggle(HIDDEN_CLASS, !p.translationVisible);
        }
        return true;
      },

      // 收集「窗口内且尚未翻译」的段落。返回 JSON 串：[{id, text}, ...]
      // [limit] 是一屏内的上限：一眼望去能读到的段落数有限，再多只是把队列撑长、
      // 让用户正在看的那几段排得更靠后。
      collectVisibleTargets: function(ahead, limit) {
        var list = candidates(document.body);
        var out = [];
        for (var i = 0; i < list.length; i++) {
          if (out.length >= limit) break;
          var el = list[i];
          if (el.getAttribute(DONE_ATTR)) continue;
          // 修复（见 docs/bugs/BUG-3370-reader-translation-span-wrap-stops.md）：
          // 阅读器会把句子包进 <SPAN class="fushi-senten"> 做逐句音频高亮，段落从
          // <P>文本</P> 变成 <P><SPAN>文本</SPAN></P>。原 hasOwnText 只认「直接文本
          // 子节点」，此时返回 false 把整段跳过，表现为「滚动/高亮后翻译停止」。
          // 语义块候选（p/li/…）应以整体 textContent 是否非空为判据。
          if (!(el.textContent || '').trim()) continue;
          if (!inWindow(el, ahead)) continue;
          var text = (el.textContent || '').trim();
          // 太短的片段（页码、分隔线、"…"）译出来也没有对照价值，纯浪费往返。
          if (text.length < 2) continue;
          out.push({ id: ensureId(el), text: text });
        }
        return JSON.stringify(out);
      },

      // 回填译文：插源段落的**下一个兄弟**。
      // 位置选「兄弟」而非「子节点」是有意的——塞进源节点内部会改变它的
      // textContent，进而污染分页 / 查词 / 学习单位计数那几条链路（它们都按 TextNode
      // 遍历同一份 DOM）。作为兄弟节点，源段落的 textContent 逐字不变。
      applyTranslation: function(id, text) {
        return applyTranslationOne(id, text);
      },

      // 按归一化正文回填译文：跨文档重建 / 重排版后，data-fushi-translation-id
      // 会被重新分配（ft-1 可能指向完全不同的段落），按 id 回填会把译文插错段。
      // 正文文本才是段落的稳定身份，与 Dart 侧 cacheKeyFor 同口径。
      applyTranslationByText: function(key, text) {
        if (!key) return false;
        var list = candidates(document.body);
        for (var i = 0; i < list.length; i++) {
          var el = list[i];
          if (el.getAttribute(DONE_ATTR)) continue;
          var normalized = (el.textContent || '').trim().replace(/\s+/g, ' ');
          if (normalized !== key) continue;
          return applyTranslationToElement(el, ensureId(el), text);
        }
        return false;
      },

      // 长按「换一个翻译」专用：按归一化正文定位**已有译文**的源段落并替换译文块，
      // 同时更新 WebView 本地缓存，避免滚回时又被旧译文即时回填。
      replaceTranslationByText: function(key, text) {
        if (!key || !text) return false;
        var list = candidates(document.body);
        for (var i = 0; i < list.length; i++) {
          var el = list[i];
          var normalized = (el.textContent || '').trim().replace(/\s+/g, ' ');
          if (normalized !== key) continue;
          var ok = applyTranslationToElement(el, ensureId(el), text);
          if (ok) cacheMap[key] = text;
          return ok;
        }
        return false;
      },

      // 批量回填已缓存译文：回翻旧章 / 重进阅读器时，DOM 是新重建的，
      // 若只靠滚动逐屏扫描要等 350ms 防抖 + 每屏 12 段慢慢回填。这里一次 eval
      // 收集当前文档里命中缓存的段落，按 rAF 分批插入：只回填首屏附近的
      // [maxCount] 段，其余等滚动到时由可见段扫描命中缓存逐屏补上。
      // 一次性把整章上百个译文块同步塞进 DOM 会触发整章重排、顶住翻页帧，
      // 这正是「缓存都做好了反而卡」的根因。
      // [map] 为 {归一化正文: 译文}，归一化规则与 Dart 侧 cacheKeyFor 一致。
      applyCachedTranslations: function(map, maxCount) {
        if (!map) return 0;
        var limit = (typeof maxCount === 'number' && maxCount > 0)
          ? maxCount : 12;
        var list = candidates(document.body);
        var pending = [];
        for (var i = 0; i < list.length && pending.length < limit; i++) {
          var el = list[i];
          if (el.getAttribute(DONE_ATTR)) continue;
          var text = (el.textContent || '').trim();
          if (text.length < 2) continue;
          var key = text.replace(/\s+/g, ' ');
          var translated = map[key];
          if (typeof translated !== 'string' || !translated) continue;
          pending.push({ el: el, translated: translated });
        }
        var total = pending.length;
        var cursor = 0;
        function step() {
          var end = Math.min(cursor + 6, pending.length);
          for (; cursor < end; cursor++) {
            var item = pending[cursor];
            applyTranslationToElement(item.el, ensureId(item.el), item.translated);
          }
          if (cursor < pending.length) requestAnimationFrame(step);
        }
        if (total > 0) {
          if (typeof requestAnimationFrame === 'function') {
            requestAnimationFrame(step);
          } else {
            step();
          }
        }
        return total;
      },

      // 把已落盘的译文一次注入 WebView 本地缓存，并立即回填当前视口。
      // 之后滚动由 hookScroll 在页面本地即时回填，不再等 Dart 350ms 防抖 + 跨桥往返。
      applyVisibleCachedTranslations: function(map, limit) {
        if (map) {
          for (var k in map) {
            if (Object.prototype.hasOwnProperty.call(map, k)) cacheMap[k] = map[k];
          }
        }
        return applyVisibleFromCache(limit);
      },

      // 在线新译出一句时增量并入本地缓存，后续滚回该段也能即时显示。
      mergeCache: function(patch) {
        if (!patch) return 0;
        var added = 0;
        for (var k in patch) {
          if (Object.prototype.hasOwnProperty.call(patch, k)) {
            cacheMap[k] = patch[k];
            added++;
          }
        }
        return added;
      },

      setVisible: function(visible) {
        if (!document.body) return false;
        document.body.classList.toggle(HIDDEN_CLASS, !visible);
        return true;
      },

      // 清掉全部译文 DOM 与标记，让下一次收集能重新翻 constitution 全部段落。
      // [resetIds] = 连 id 一起抹掉，用于「换了目标语言」这类必须重译的场景。
      clear: function(resetIds) {
        pendingCandidates = null;
        pendingCursor = 0;
        var blocks = document.querySelectorAll('.' + BLOCK_CLASS);
        for (var i = 0; i < blocks.length; i++) {
          var b = blocks[i];
          if (b.parentNode) b.parentNode.removeChild(b);
        }
        var marked = document.querySelectorAll('[' + DONE_ATTR + ']');
        for (var j = 0; j < marked.length; j++) {
          marked[j].removeAttribute(DONE_ATTR);
          if (resetIds) marked[j].removeAttribute(ID_ATTR);
        }
        return true;
      }
    };
  })();
}
""";

/// [kTranslationJs] 的 Dart 侧调用集合。
///
/// 与 `ReaderPaginationScripts` 同范式：每个 [Invocation] 返回一段**可在
/// `evaluateJavascript` 里直接跑**的 JS；存在性守卫（`typeof ... === 'function'`）
/// 照抄 BUG-1743 的教训——未实现该方法的 shell 上裸调会抛 TypeError，而 JS 异常在
/// 移动端一般不回传成 Dart 异常，症状只是「点了没反应」。
class ReaderTranslationScripts {
  const ReaderTranslationScripts._();

  static String installInvocation() =>
      '(window.fushiTranslation && window.fushiTranslation.applyConfig) '
      '? window.fushiTranslation.applyConfig(window.__fushiReaderConfig || {}) : false';

  /// 收集窗口内待译段落，返回 JSON 文本（`[{id, text}]`）。
  static String collectVisibleTargetsInvocation({
    int aheadPx = 600,
    int limit = 12,
  }) =>
      '(window.fushiTranslation && '
      'typeof window.fushiTranslation.collectVisibleTargets === "function") '
      '? window.fushiTranslation.collectVisibleTargets($aheadPx, $limit) : "[]"';

  /// 把译文插到目标段落下面。
  static String applyTranslationInvocation(String targetId, String text) =>
      '(window.fushiTranslation && '
      'typeof window.fushiTranslation.applyTranslation === "function") '
      '? window.fushiTranslation.applyTranslation(${_literal(targetId)}, '
      '${_literal(text)}) : false';

  /// 按归一化正文回填译文，避免重排版后 id 漂移导致插错段。
  static String applyTranslationByTextInvocation(
    String sourceKey,
    String text,
  ) =>
      '(window.fushiTranslation && '
      'typeof window.fushiTranslation.applyTranslationByText === "function") '
      '? window.fushiTranslation.applyTranslationByText(${_literal(sourceKey)}, '
      '${_literal(text)}) : false';

  /// 长按重译：替换已经回填的译文块，并同步 WebView 本地缓存。
  static String replaceTranslationByTextInvocation(
    String sourceKey,
    String text,
  ) =>
      '(window.fushiTranslation && '
      'typeof window.fushiTranslation.replaceTranslationByText === "function") '
      '? window.fushiTranslation.replaceTranslationByText(${_literal(sourceKey)}, '
      '${_literal(text)}) : false';

  /// 一次性把 {归一化正文: 译文} 里命中的段落回填到当前文档。
  /// [maxCount] 限制单次回填段数，避免整章上百个译文块同步插 DOM 顶住翻页帧。
  static String applyCachedTranslationsInvocation(
    Map<String, String> entries, {
    int maxCount = 12,
  }) =>
      '(window.fushiTranslation && '
      'typeof window.fushiTranslation.applyCachedTranslations === "function") '
      '? window.fushiTranslation.applyCachedTranslations('
      '${jsonEncode(entries)}, $maxCount) : 0';

  /// 开书即回填当前视口内命中缓存的段落（不等滚动防抖）。
  static String applyVisibleCachedTranslationsInvocation(
    Map<String, String> entries, {
    int limit = 12,
  }) =>
      '(window.fushiTranslation && '
      'typeof window.fushiTranslation.applyVisibleCachedTranslations === "function") '
      '? window.fushiTranslation.applyVisibleCachedTranslations('
      '${jsonEncode(entries)}, $limit) : 0';

  /// 在线新译出一句时增量并入 WebView 侧本地缓存。
  static String mergeCacheInvocation(Map<String, String> patch) =>
      '(window.fushiTranslation && '
      'typeof window.fushiTranslation.mergeCache === "function") '
      '? window.fushiTranslation.mergeCache(${jsonEncode(patch)}) : 0';

  /// 译文显隐（不改 DOM，只切 body 上的 class）。
  static String setVisibleInvocation(bool visible) =>
      '(window.fushiTranslation && '
      'typeof window.fushiTranslation.setVisible === "function") '
      '? window.fushiTranslation.setVisible($visible) : false';

  /// 清空译文。[resetIds] = 连段落 id 一起抹掉（换了目标语言时必须重译）。
  static String clearInvocation({bool resetIds = false}) =>
      '(window.fushiTranslation && '
      'typeof window.fushiTranslation.clear === "function") '
      '? window.fushiTranslation.clear($resetIds) : false';

  /// 样式热更新：改了颜色 / 不透明度之后直接下发，**不需要翻章**。
  static String liveUpdateInvocation({
    required String color,
    required double opacity,
    required bool visible,
  }) {
    final String patch =
        '{"translationColor":${_literal(color)},'
        '"translationOpacity":$opacity,'
        '"translationVisible":$visible}';
    return '(window.fushiTranslation && window.fushiTranslation.applyStyle) '
        '? window.fushiTranslation.applyStyle($patch) : false';
  }

  static String _literal(String value) => jsonEncode(value);
}
