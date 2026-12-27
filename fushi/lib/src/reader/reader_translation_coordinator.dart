/// 阅读器翻译队列的调度核心。
///
/// ## 为什么单独拎一层，且不 import Flutter、不做 IO
///
/// 「队列、去重、缓存、换章作废」是纯逻辑：只要能注入一个假的翻译函数，整套行为
/// 都能用 `package:test` 跑出来，不需要 WebView、不需要网络、不需要 binding。真实翻译
/// 由 `packages/fushi_engine/lib/translation/` 负责，本页面逻辑才上层打交道。
///
/// 分层的目的是把这四条**容易出错且难以手测**的不变量钉死：
///   1. **同一段落不会被排两次**（在飞的也算）；
///   2. **同一段正文不会被译第二遍**（跨章节 / 来回滚动都按正文做 key）；
///   3. **一次只飞一个请求**——用户只会看当前这屏，串行才不会出现「第十段比第一段
///      先回来」这种乱序感；
///   4. **换章后旧章的在途结果必须丢弃**，否则会出现「上一章的译文插到这一章的段落上」，
///      而且很难复现。
///
/// 失败的段落另有一条：**永不永久放弃，但必须按阶梯冷却**。一次失败只是把它放进冷却
/// 池、算好下次重试时刻；连续失败时连请求间隔一起拉长（429/5xx/超时的还翻倍），端点
/// 缓过来就自动补上，不需要用户做任何操作。旧的「失败 4 次永久冷却」会让端点一次抖动
/// 变成「整章后半段再也不翻译」（BUG-3369），用限流保护换了阅读连续性，得不偿失。
library;

import 'dart:async';

/// 一个待译段落。[id] 只在单次文档生命周期内稳定（由 JS 侧分配），用于回填定位；
/// [text] 才是跨章去重与缓存的依据。
///
/// [prefetch] 标记「后台章节预取」的段落：它们只把译文写进缓存、不回填 DOM，
/// 优先级低于当前可见段，失败也不进重试冷却池（预取是尽力而为，下次换章重排即可）。
/// [force] 标记用户主动「换一个翻译」：绕过缓存与失败冷却，强制重新请求引擎，
/// 成功后覆盖缓存并替换 DOM 上已有的译文块。
class ReaderTranslationTarget {
  const ReaderTranslationTarget({
    required this.id,
    required this.text,
    this.prefetch = false,
    this.force = false,
  });

  final String id;
  final String text;
  final bool prefetch;
  final bool force;

  @override
  String toString() => 'ReaderTranslationTarget($id)';
}

/// 每段失败后的**重试等待时长**。返回「这段还要等多久才允许再试一次」。
///
/// [failureCode] 是 [ReaderTranslationFailure.code]，[attempts] 是该段累计失败次数
/// （首次失败时 = 1）。调用方用它排下一次重试的时刻。
typedef ReaderTranslationCooldown =
    Duration Function(String failureCode, int attempts);

/// 失败∞次也**不永久放弃**（BUG-3369：旧的「失败 4 次永久冷却」让整章后半段再也
/// 翻译不出来，用户看到的就是「翻到一半就不翻了」）；但每次失败的等待必须按阶梯
/// 拉长，否则正在限流的端点会被越打越糟。
///
/// 阶梯：2s → 5s → 15s → 30s → 60s → 60s …；限流类失败（429 / rate_limited /
/// timeout）翻倍——端点明确说了「慢点」，就该真的慢点。
Duration defaultReaderTranslationCooldown(String failureCode, int attempts) {
  const List<Duration> steps = <Duration>[
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(seconds: 60),
  ];
  const Duration cap = Duration(seconds: 60);
  final int index = (attempts < 1 ? 1 : attempts) - 1;
  final Duration base = index < steps.length ? steps[index] : cap;
  final bool throttled =
      failureCode == 'http_429' ||
      failureCode == 'rate_limited' ||
      failureCode == 'timeout';
  return throttled ? base * 2 : base;
}

/// 翻译失败。[code] 是可直接显示的短码（`network_error` / `http_401` / ...），
/// 不含 URL 与响应体——那些可能回显凭据。
class ReaderTranslationFailure implements Exception {
  const ReaderTranslationFailure(this.code);

  final String code;

  @override
  String toString() => 'ReaderTranslationFailure: $code';
}

/// 一段过去失败过的段落此刻的状态。
class _FailedEntry {
  _FailedEntry({
    required this.target,
    required this.attempts,
    required this.nextAttemptAt,
  });

  final ReaderTranslationTarget target;
  int attempts;
  DateTime nextAttemptAt;

  /// 已经被重排回队列（正在等 / 正在飞）。带上这个标记才不会丢掉累计失败次数，
  /// 又不会被 [flushRetries] 反复重排。
  bool requeued = false;
}

/// 一次出队的结局。成功带 [translatedText]，失败带 [failureCode]，二者恰有一个非空。
/// [sourceKey] 是持久化缓存用的归一化原文（仅成功时非空）；[isPrefetch] 标明这是
/// 后台章节预取段（调度层据此不往 DOM 回填）；[force] 标明这是用户主动重译，
/// 需要替换 DOM 上已有的译文块而不是跳过。
class ReaderTranslationOutcome {
  ReaderTranslationOutcome.success({
    required this.targetId,
    required this.translatedText,
    this.sourceKey,
    this.isPrefetch = false,
    this.force = false,
  }) : failureCode = null;

  ReaderTranslationOutcome.failure({
    required this.targetId,
    required this.failureCode,
    this.sourceKey,
    this.isPrefetch = false,
    this.force = false,
  }) : translatedText = null;

  final String targetId;
  final String? translatedText;
  final String? failureCode;
  final String? sourceKey;
  final bool isPrefetch;
  final bool force;

  bool get isSuccess => translatedText != null;
}

/// 真实翻译动作：返回译文，失败抛 [ReaderTranslationFailure]。
typedef ReaderTranslationFetch = Future<String> Function(String text);

/// 两次翻译请求之间的最小间隔（健康状态）：网页翻译端点（彩云）有速率限制，不打节流
/// 会瞬间打爆 → 触发限流失败 → 整章不翻。用户反馈「是不是翻译太快了」即此。
const Duration kMinRequestInterval = Duration(milliseconds: 800);

/// [kMinRequestInterval] 在连续失败时可被拉到的上限：再慢也不越过这道线，否则端点
/// 恢复了用户也要干等。
const Duration kMaxRequestInterval = Duration(seconds: 8);

/// 后台章节预取的最小请求间隔。预取不面向当前屏、没有即时性诉求，故意比可见段
/// 慢得多（2.5s/段 ≈ 24 段/分钟），主动远离网页翻译端点的速率红线；实测
/// 800ms/段连打约 64 段就会触发 http_403。
const Duration kPrefetchMinRequestInterval = Duration(milliseconds: 800);

/// 后台预取一次并行发出的段数（默认 1 保持串行与测试确定性；阅读器装配时
/// 提高以让预取吞吐超过阅读速度，避免「看到哪才翻到哪」）。
const int kDefaultPrefetchConcurrency = 1;

/// 命中限流（429 / 403 / rate_limited）后预取暂停的起始时长，按 30s → 60s → 120s
/// 递增；暂停期间可见段仍可正常翻译，只有后台预取让路。
const Duration kPrefetchRateLimitBackoff = Duration(seconds: 30);
const Duration kPrefetchRateLimitBackoffCap = Duration(seconds: 120);

/// 是否属于端点限流 / 过载类失败，需要主动放慢而不是继续按原速率打。
bool isReaderTranslationRateLimit(String code) =>
    code == 'http_429' ||
    code == 'http_403' ||
    code == 'rate_limited' ||
    code == 'timeout';

/// 段落队列调度器。
class ReaderTranslationCoordinator {
  ReaderTranslationCoordinator({
    required this.fetch,
    // 上限必须覆盖 DB 的 kReaderTranslationCacheMaxEntries(20000)：
    // 超长书（本设备实测 TTS 48082 句、段落上万）若内存只留 300/6000 条，
    // 读到后半段时前面的译文明明在 DB 里却会被淘汰，导致重译或回填慢。
    // 30000 条短译文（按每条 ~60 字估）约几 MB 内存，留足余量。
    this.maxCachedEntries = 30000,
    this.onOutcome,
    this.cooldown = defaultReaderTranslationCooldown,
    this.minRequestInterval = kMinRequestInterval,
    this.maxRequestInterval = kMaxRequestInterval,
    this.prefetchMinInterval = kPrefetchMinRequestInterval,
    this.prefetchConcurrency = kDefaultPrefetchConcurrency,
    this.rateLimitBackoff = kPrefetchRateLimitBackoff,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// 注入的翻译实现。
  final ReaderTranslationFetch fetch;

  /// 译文缓存的条目上限。超过后丢掉最早的一半（近似 LRU，用 Map 的插入顺序）。
  final int maxCachedEntries;

  /// 出队结局的回流口。调用方据此把译文回填到 WebView。
  ///
  /// 故意不是构造期 `final`：scheduler 允许注入一个已构造好的实例（测试要用自定义
  /// 冷却策略），那时它的回流口必须能被改写，否则译文没有出口、测试只会看到「什么
  /// 都没发生」。
  void Function(ReaderTranslationOutcome outcome)? onOutcome;

  /// 译文成功落地的持久化出口。与 [onOutcome] 的区别：**不受换章世代号影响**——
  /// 预取段正在飞的时候用户翻了章，译文不该回填到新文档，但原文→译文的映射是
  /// 全局可复用的，仍要落盘，否则预取白做。
  void Function(String sourceKey, String translatedText)? onPersist;

  /// 失败重试的等待策略。默认 [defaultReaderTranslationCooldown]，测试可换掉。
  final ReaderTranslationCooldown cooldown;

  /// 时钟注入点。由此[flushRetries] 的到期判定可以在测试里被确定性推进，
  /// 不必真的睡几十秒。
  final DateTime Function() _now;

  final List<ReaderTranslationTarget> _queue = <ReaderTranslationTarget>[];
  final Set<String> _queuedIds = <String>{};
  final Set<String> _inFlightIds = <String>{};

  /// 失败过的段落 → 它的重试时刻与已失败次数。**永不永久冷却**：每次到达
  /// [nextAttemptAt] 就再排一次（等待时长按 [cooldown] 阶梯增长）。
  ///
  /// 旧的 `_failureCount` + `_maxRetries = 4` 就是 BUG-3369 的成因：读到十几段后端点
  /// 抖一下，这些段各自攒满 4 次失败后就被判死刑，整章后半段再也不会有译文，而用户
  /// 侧没有任何提示——表现为「翻译到一半就不翻了」。
  final Map<String, _FailedEntry> _failed = <String, _FailedEntry>{};

  /// 失败段落池的上限。只有在**整章大量段落持续失败**的极端情况下才会触到；触到时
  /// 丢最早进池的那批（它们的下一次重试排在最后、最不急着救），保住队列有界。
  static const int _maxFailedEntries = 200;

  /// 连续失败次数（跨段落计数）。只用来控制节流节奏：连续失败说明端点正在不好过，
  /// 必须放慢而不是维持原速率猛打；**任何一次成功就归零**。
  int _consecutiveFailures = 0;

  /// 正文 → 译文。Map 保持插入顺序，用于近似 LRU 的淘汰。
  final Map<String, String> _cache = <String, String>{};

  bool _draining = false;

  /// 两次翻译请求之间的最小间隔（健康状态）：网页翻译端点（彩云）有速率限制，不打
  /// 节流会瞬间打爆 → 触发限流失败 → 整章不翻。用户反馈「是不是翻译太快了」即此。
  ///
  /// 与 [maxRequestInterval] 一样做成可注入：真实速率限制策略只有运行期才知道，
  /// 测试要能把它关掉，否则每段后面都得真睡一秒。
  final Duration minRequestInterval;

  /// 连续失败时节流的上限：再慢也不越过这道线，否则端点恢复了用户也要干等。
  final Duration maxRequestInterval;

  /// 后台预取段的最小请求间隔（默认 800ms，见 [kPrefetchMinRequestInterval]）。
  final Duration prefetchMinInterval;

  /// 连续预取段一次并行发出的路数（可见段始终串行优先）。
  final int prefetchConcurrency;

  /// 命中限流后预取暂停的起始时长，可按 2 的幂退避到 [kPrefetchRateLimitBackoffCap]。
  final Duration rateLimitBackoff;

  /// 后台预取段独立的失败重试池。与可见段的 [_failed] 分开，避免预取失败污染
  /// 当前屏的冷却阶梯 / 自主重试轮询，同时让限流恢复后预取能自己补回来。
  final Map<String, _FailedEntry> _prefetchFailed = <String, _FailedEntry>{};

  /// 限流时预取暂停到此为止；可见段不受影响，仍按正常节流推进。
  DateTime? _prefetchPausedUntil;

  /// 连续限流次数（成功即清零），用于 30s → 60s → 120s 退避。
  int _rateLimitStreak = 0;

  /// 上次真正发出请求的时刻，用于节流。
  DateTime? _lastRequestAt;

  /// 世代号。每次 [cancel] 自增：换了章，此前发出去的在途请求回来时会被判作废。
  int _generation = 0;

  int get generation => _generation;

  int get pendingCount => _queue.length;

  int get inFlightCount => _inFlightIds.length;

  int get cachedCount => _cache.length;

  bool get isIdle => _queue.isEmpty && _inFlightIds.isEmpty;

  /// 还有失败段落等着重试（冷却还没到期、也没被重排的才算）。
  bool get hasPendingRetry =>
      _failed.values.any((_FailedEntry e) => !e.requeued);

  /// 后台预取段是否还有等着重试的（独立于可见段失败池）。
  bool get hasPendingPrefetchRetry =>
      _prefetchFailed.values.any((_FailedEntry e) => !e.requeued);

  /// 下一次重试可以开始的时刻。没有待重试段落时为 null。
  ///
  /// 调用方（scheduler）据此安排定时器：到点了自然就来重排，**不需要用户再去滚一下**。
  DateTime? get nextRetryAt {
    DateTime? earliest;
    for (final _FailedEntry entry in [
      ..._failed.values,
      ..._prefetchFailed.values,
    ]) {
      if (entry.requeued) continue;
      final DateTime at = entry.nextAttemptAt;
      if (earliest == null || at.isBefore(earliest)) earliest = at;
    }
    return earliest;
  }

  /// 当前的请求节流间隔：连续失败越多越慢，成功后回到 [minRequestInterval]。
  Duration get requestInterval {
    if (_consecutiveFailures <= 0) return minRequestInterval;
    final int shift = _consecutiveFailures > 4 ? 4 : _consecutiveFailures;
    final Duration scaled = minRequestInterval * (1 << shift);
    return scaled > maxRequestInterval ? maxRequestInterval : scaled;
  }

  /// 缓存 key：压缩掉空白差异。
  ///
  /// 同一段正文在重排后可能带着不同的换行 / 多空格（书籍 HTML 千奇百怪），按原样做 key
  /// 会让同一段被反复翻译；差一个空格就 cache miss 的话，缓存等于没有。
  String cacheKeyFor(String text) =>
      text.trim().replaceAll(RegExp(r'\s+'), ' ');

  String? peekCache(String text) => _cache[cacheKeyFor(text)];

  /// 灌入持久化译文（按 LRU 从旧到新的顺序传入）。已存在的 key 不覆盖，
  /// 避免把刚译出的新结果冲回旧值。
  void seedCache(Map<String, String> entries) {
    for (final MapEntry<String, String> entry in entries.entries) {
      _cache.putIfAbsent(entry.key, () => entry.value);
    }
    // 按 updatedAt 升序灌入，末尾即最近使用；历史译文可能远超内存上限，
    // 直接裁到上限，保留最近的一批即可（磁盘缓存仍在，需要时可再读）。
    if (_cache.length > maxCachedEntries) {
      final List<String> oldest = _cache.keys
          .take(_cache.length - maxCachedEntries)
          .toList(growable: false);
      for (final String key in oldest) {
        _cache.remove(key);
      }
    }
  }

  /// 当前内存译文快照，供 JS 侧一次性批量回填当前文档。
  Map<String, String> cachedEntriesSnapshot() =>
      Map<String, String>.from(_cache);

  /// 投递一批**当前可见**待译段落。已缓存的立即以成功结局回流；其余入队，
  /// 且一律排在后台预取段之前（用户正在看的段落永远优先）。
  ///
  /// 若某段此前以预取身份在队里等着，这次可见扫描点名它时会被提升为高优先级，
  /// 而不是重复排一条（[enqueue] 的去重契约不变）。
  Future<void> enqueue(List<ReaderTranslationTarget> targets) async {
    for (final ReaderTranslationTarget target in targets) {
      if (target.text.trim().isEmpty) continue;
      // ① 已在队列 / 在飞的不重复排；② 冷却还没过的段不重复排——它留在失败池里，
      //    到期由 [flushRetries] 自己回来（用户不滚动也会回来，这是「连续翻译」的关键）。
      if (_inFlightIds.contains(target.id)) continue;
      if (_queuedIds.contains(target.id)) {
        if (!target.prefetch) _promotePrefetch(target.id);
        continue;
      }
      // 主动重译：绕过失败冷却与译文缓存，把旧译文换成引擎重新给的结果。
      if (target.force) {
        _failed.remove(target.id);
      } else {
        final _FailedEntry? cooling = _failed[target.id];
        if (cooling != null && !cooling.requeued) continue;
      }

      final String? cached = target.force ? null : peekCache(target.text);
      if (cached != null) {
        _emit(
          ReaderTranslationOutcome.success(
            targetId: target.id,
            translatedText: cached,
            sourceKey: cacheKeyFor(target.text),
          ),
        );
        continue;
      }

      _queuedIds.add(target.id);
      _insertUrgent(target);
    }
    if (_queue.isNotEmpty) {
      unawaited(_drain());
    }
  }

  /// 投递一批后台章节预取段落。只排未缓存、未排队、未在飞的段，追加在队尾；
  /// 当前可见段随时可以插到它们前面。
  Future<void> enqueuePrefetch(List<ReaderTranslationTarget> targets) async {
    bool added = false;
    for (final ReaderTranslationTarget target in targets) {
      if (!target.prefetch || target.text.trim().isEmpty) continue;
      if (_queuedIds.contains(target.id) || _inFlightIds.contains(target.id)) {
        continue;
      }
      final _FailedEntry? cooling = _prefetchFailed[target.id];
      if (cooling != null && !cooling.requeued) continue;
      if (peekCache(target.text) != null) continue;
      _queuedIds.add(target.id);
      _queue.add(target);
      added = true;
    }
    if (added) unawaited(_drain());
  }

  /// 把预取段提升到所有预取段之前；不在队列里或本来就是高优先级则 no-op。
  void _promotePrefetch(String id) {
    final int index = _queue.indexWhere(
      (ReaderTranslationTarget t) => t.id == id,
    );
    if (index < 0 || !_queue[index].prefetch) return;
    final ReaderTranslationTarget target = _queue.removeAt(index);
    _insertUrgent(target);
  }

  /// 插到第一个预取段之前（没有预取段则追加到队尾）。
  void _insertUrgent(ReaderTranslationTarget target) {
    final int firstPrefetch = _queue.indexWhere(
      (ReaderTranslationTarget t) => t.prefetch,
    );
    if (firstPrefetch < 0) {
      _queue.add(target);
    } else {
      _queue.insert(firstPrefetch, target);
    }
  }

  /// 把**已经到点**的失败段落重新排回队列。返回这次重排了几段。
  ///
  /// 由 scheduler 在定时器到点时调用（失败的那一刻就算好下一次时刻）。把重排放在
  /// 这里而不是等下一次滚动——用户可能只是停着读，这一屏失败的那几段要自己回来。
  Future<int> flushRetries() async {
    final DateTime now = _now();
    final List<ReaderTranslationTarget> due = <ReaderTranslationTarget>[];
    final List<ReaderTranslationTarget> duePrefetch =
        <ReaderTranslationTarget>[];
    for (final _FailedEntry entry in _failed.values) {
      if (entry.requeued || entry.nextAttemptAt.isAfter(now)) continue;
      entry.requeued = true;
      due.add(entry.target);
    }
    for (final _FailedEntry entry in _prefetchFailed.values) {
      if (entry.requeued || entry.nextAttemptAt.isAfter(now)) continue;
      entry.requeued = true;
      duePrefetch.add(entry.target);
    }
    if (due.isEmpty && duePrefetch.isEmpty) return 0;
    // 条目**留在池里**（只是标了已重排）：累计失败次数要靠它带给下一次尝试，冷却阶梯
    // 才不会每次重排都从 2s 从头开始。真正出队那一刻由 `_drain` 摘掉。
    if (due.isNotEmpty) await enqueue(due);
    if (duePrefetch.isNotEmpty) await enqueuePrefetch(duePrefetch);
    return due.length + duePrefetch.length;
  }

  /// 换章 / 重排：作废队列与在途请求。
  ///
  /// 失败池一起清：那里的 id 属于**上一份文档**，DOM 重建后即使撞到同名 id 也不是同一
  /// 段了，重排只会白白往已经不存在的元素上发请求。
  ///
  /// [keepFailed] 保留下来只为语义完整：换了目标语言时用 [reset] 清缓存与失败池。
  void cancel({bool keepFailed = true}) {
    _generation++;
    _queue.clear();
    _queuedIds.clear();
    _failed.clear();
    _prefetchFailed.clear();
    _prefetchPausedUntil = null;
    _rateLimitStreak = 0;
    if (!keepFailed) {
      _consecutiveFailures = 0;
    }
  }

  /// 清空一切（含缓存与失败池）：换了目标语言时用，否则会直接拿旧语言的译文回填。
  void reset() {
    cancel(keepFailed: false);
    _cache.clear();
  }

  Future<void> _drain() async {
    if (_draining) return;
    _draining = true;
    try {
      while (_queue.isNotEmpty) {
        final int ownGeneration = _generation;
        // 命中限流后后台预取让路：可见段仍可正常翻译，只有预取暂停到退避截止时刻。
        int takeIndex = 0;
        final DateTime? pausedUntil = _prefetchPausedUntil;
        if (pausedUntil != null && _now().isBefore(pausedUntil)) {
          final int urgent = _queue.indexWhere(
            (ReaderTranslationTarget t) => !t.prefetch,
          );
          if (urgent >= 0) {
            takeIndex = urgent;
          } else {
            await Future<void>.delayed(pausedUntil.difference(_now()));
            if (ownGeneration != _generation) continue;
            if (_queue.isEmpty) break;
            final int urgentAfter = _queue.indexWhere(
              (ReaderTranslationTarget t) => !t.prefetch,
            );
            takeIndex = urgentAfter >= 0 ? urgentAfter : 0;
          }
        }
        final ReaderTranslationTarget first = _queue.removeAt(takeIndex);
        _queuedIds.remove(first.id);
        final List<ReaderTranslationTarget> batch = <ReaderTranslationTarget>[
          first,
        ];
        // 后台预取允许一次并行多路：可见段仍串行优先、命中限流时整批暂停，
        // 预取吞吐必须超过阅读速度才可能「看到之前就译好」。
        if (first.prefetch && prefetchConcurrency > 1) {
          while (batch.length < prefetchConcurrency && _queue.isNotEmpty) {
            final ReaderTranslationTarget next = _queue.first;
            if (!next.prefetch) break;
            final DateTime? paused = _prefetchPausedUntil;
            if (paused != null && _now().isBefore(paused)) break;
            _queue.removeAt(0);
            _queuedIds.remove(next.id);
            batch.add(next);
          }
        }
        for (final ReaderTranslationTarget t in batch) {
          _inFlightIds.add(t.id);
        }
        final List<({String? translated, String? failureCode})> results =
            await Future.wait(batch.map(_fetchOne));

        for (int i = 0; i < batch.length; i++) {
          _inFlightIds.remove(batch[i].id);
          _finishOne(
            batch[i],
            results[i].translated,
            results[i].failureCode,
            ownGeneration,
          );
        }
      }
    } finally {
      _draining = false;
    }
  }

  Future<({String? translated, String? failureCode})> _fetchOne(
    ReaderTranslationTarget target,
  ) async {
    String? translated;
    String? failureCode;
    try {
      final DateTime now = _now();
      if (_lastRequestAt != null) {
        final Duration since = now.difference(_lastRequestAt!);
        Duration interval = requestInterval;
        if (target.prefetch && interval < prefetchMinInterval) {
          interval = prefetchMinInterval;
        }
        if (since < interval) {
          await Future.delayed(interval - since);
        }
      }
      translated = await fetch(target.text).timeout(
        const Duration(seconds: 20),
        onTimeout: () => throw const ReaderTranslationFailure('timeout'),
      );
    } on ReaderTranslationFailure catch (failure) {
      failureCode = failure.code;
    } catch (_) {
      failureCode = 'unknown';
    } finally {
      _lastRequestAt = _now();
    }
    return (translated: translated, failureCode: failureCode);
  }

  void _finishOne(
    ReaderTranslationTarget target,
    String? translated,
    String? failureCode,
    int ownGeneration,
  ) {
    final Map<String, _FailedEntry> failurePool = target.prefetch
        ? _prefetchFailed
        : _failed;
    final int previousAttempts = failurePool.remove(target.id)?.attempts ?? 0;
    // 成功先落缓存与持久化，再判世代：换章时预取译文不该回填到新文档，
    // 但「原文 → 译文」映射是全局可复用的，仍要落盘，否则预取白做。
    final String key = cacheKeyFor(target.text);
    if (translated != null && translated.trim().isNotEmpty) {
      _consecutiveFailures = 0;
      _rateLimitStreak = 0;
      _prefetchPausedUntil = null;
      _remember(target.text, translated);
      onPersist?.call(key, translated);
      if (ownGeneration != _generation) return;
      _emit(
        ReaderTranslationOutcome.success(
          targetId: target.id,
          translatedText: translated,
          sourceKey: key,
          isPrefetch: target.prefetch,
          force: target.force,
        ),
      );
    } else {
      final String code = failureCode ?? 'empty_response';
      if (target.prefetch) {
        _consecutiveFailures++;
        if (isReaderTranslationRateLimit(code)) {
          _rateLimitStreak++;
          final int shift = _rateLimitStreak - 1 > 3 ? 3 : _rateLimitStreak - 1;
          Duration backoff = rateLimitBackoff * (1 << shift);
          if (backoff > kPrefetchRateLimitBackoffCap) {
            backoff = kPrefetchRateLimitBackoffCap;
          }
          _prefetchPausedUntil = _now().add(backoff);
        }
        final int attempts = previousAttempts + 1;
        _prefetchFailed[target.id] = _FailedEntry(
          target: target,
          attempts: attempts,
          nextAttemptAt: _now().add(cooldown(code, attempts)),
        );
        if (_prefetchFailed.length > _maxFailedEntries) {
          final List<String> oldest = _prefetchFailed.keys
              .take(_prefetchFailed.length - _maxFailedEntries)
              .toList(growable: false);
          for (final String id in oldest) {
            _prefetchFailed.remove(id);
          }
        }
        if (ownGeneration != _generation) return;
        _emit(
          ReaderTranslationOutcome.failure(
            targetId: target.id,
            failureCode: code,
            isPrefetch: true,
          ),
        );
        return;
      }
      if (ownGeneration != _generation) return;
      _noteFailure(target, code, previousAttempts);
      _emit(
        ReaderTranslationOutcome.failure(
          targetId: target.id,
          failureCode: code,
        ),
      );
    }
  }

  /// 记一次失败：attempts + 1，按 [cooldown] 算出下一次可以重试的时刻。
  void _noteFailure(
    ReaderTranslationTarget target,
    String code,
    int previousAttempts,
  ) {
    _consecutiveFailures++;
    final int attempts = previousAttempts + 1;
    _failed[target.id] = _FailedEntry(
      target: target,
      attempts: attempts,
      nextAttemptAt: _now().add(cooldown(code, attempts)),
    );
    if (_failed.length > _maxFailedEntries) {
      // 极端情况（整章持续失败）下的有界保证：丢最早进池的那批。
      final List<String> oldest = _failed.keys
          .take(_failed.length - _maxFailedEntries)
          .toList(growable: false);
      for (final String id in oldest) {
        _failed.remove(id);
      }
    }
  }

  void _remember(String source, String translated) {
    final String key = cacheKeyFor(source);
    _cache.remove(key); // 重插入，维持 Map 的「最近使用在后」顺序
    _cache[key] = translated;
    if (_cache.length > maxCachedEntries) {
      final int drop = _cache.length - (maxCachedEntries ~/ 2);
      final List<String> oldest = _cache.keys
          .take(drop)
          .toList(growable: false);
      for (final String key in oldest) {
        _cache.remove(key);
      }
    }
  }

  void _emit(ReaderTranslationOutcome outcome) {
    final void Function(ReaderTranslationOutcome)? sink = onOutcome;
    if (sink == null) return;
    sink(outcome);
  }
}
