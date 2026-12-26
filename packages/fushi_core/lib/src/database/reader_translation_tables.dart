import 'package:drift/drift.dart';

/// 阅读器段落对照译文的持久化缓存（schema v140）。
///
/// 为什么落盘：
/// - 译文扫描只覆盖「可见段 + 下方 600px」，且不预取整章；没有落盘的话，
///   回翻上一章 / 重进阅读器都得重新走网络翻译，用户反复回看已读章节时
///   会看到大片空白或重复消耗请求配额。
/// - 章节预取（当前章 + 后两章）的产物也必须跨章、跨会话保留，否则切章后
///   预取等于白做。
///
/// key 口径与 [ReaderTranslationCoordinator.cacheKeyFor] 一致：正文
/// `trim()` 后把连续空白折叠成一个空格，跨章 / 重排 / 空白差异都能命中。
/// 主键带上 [bookKey] / [engine] / [targetLanguage]，换书、换引擎、换目标
/// 语言天然隔离，不会拿旧语言的译文回填。
///
/// 这是可重建的派生缓存，不进备份（见 `backupTableRules` 的 deviceLocal）。
@DataClassName('ReaderTranslationCacheRow')
class ReaderTranslationCache extends Table {
  /// 书 uid（`_bookUid` / `EpubBooks.uid`）。
  TextColumn get bookKey => text()();

  /// 引擎 storageValue（`caiyun` / `llm`）。
  TextColumn get engine => text()();

  /// 目标语言 storageValue（`zh` / `en` / …）。
  TextColumn get targetLanguage => text()();

  /// 归一化后的原文。
  TextColumn get sourceKey => text()();

  TextColumn get translatedText => text()();

  /// 写入时刻（毫秒），用于按 LRU 裁剪。
  IntColumn get updatedAt => integer()();

  @override
  Set<Column> get primaryKey => <Column>{
    bookKey,
    engine,
    targetLanguage,
    sourceKey,
  };
}
