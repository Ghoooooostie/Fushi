// 阅读器段落对照译文持久化缓存（schema v140）：与内存协调层同 key 口径，
// 让回翻章节、跨章预取与重进阅读器都能直接命中，不必重复走在线翻译。
part of 'database.dart';

/// 单个作用域（书 + 引擎 + 目标语言）的译文缓存上限。
/// 超过后按 updatedAt 丢掉最旧的一半，避免长期阅读把 DB 无限撑大。
const int kReaderTranslationCacheMaxEntries = 20000;

mixin _FushiDbReaderTranslation on _$FushiDatabase {
  /// 读取某本书、某引擎、某目标语言的全部持久化译文。
  /// 按 [updatedAt] 升序返回，供协调层按 LRU 顺序灌入内存缓存。
  Future<Map<String, String>> loadReaderTranslations({
    required String bookKey,
    required String engine,
    required String targetLanguage,
  }) async {
    final List<ReaderTranslationCacheRow> rows =
        await (select(readerTranslationCache)
              ..where(
                (t) =>
                    t.bookKey.equals(bookKey) &
                    t.engine.equals(engine) &
                    t.targetLanguage.equals(targetLanguage),
              )
              ..orderBy([(t) => OrderingTerm.asc(t.updatedAt)]))
            .get();
    return <String, String>{
      for (final ReaderTranslationCacheRow row in rows)
        row.sourceKey: row.translatedText,
    };
  }

  /// 写入或更新一条译文（按主键冲突更新）。
  Future<void> upsertReaderTranslation({
    required String bookKey,
    required String engine,
    required String targetLanguage,
    required String sourceKey,
    required String translatedText,
    required int updatedAt,
  }) async {
    await into(readerTranslationCache).insertOnConflictUpdate(
      ReaderTranslationCacheCompanion(
        bookKey: Value<String>(bookKey),
        engine: Value<String>(engine),
        targetLanguage: Value<String>(targetLanguage),
        sourceKey: Value<String>(sourceKey),
        translatedText: Value<String>(translatedText),
        updatedAt: Value<int>(updatedAt),
      ),
    );
  }

  /// 批量写入译文（单事务，供章节预取回填使用）。
  Future<void> upsertReaderTranslations({
    required String bookKey,
    required String engine,
    required String targetLanguage,
    required Map<String, String> entries,
    required int updatedAt,
  }) async {
    if (entries.isEmpty) return;
    await batch((Batch b) {
      b.insertAllOnConflictUpdate(
        readerTranslationCache,
        <ReaderTranslationCacheCompanion>[
          for (final MapEntry<String, String> e in entries.entries)
            ReaderTranslationCacheCompanion(
              bookKey: Value<String>(bookKey),
              engine: Value<String>(engine),
              targetLanguage: Value<String>(targetLanguage),
              sourceKey: Value<String>(e.key),
              translatedText: Value<String>(e.value),
              updatedAt: Value<int>(updatedAt),
            ),
        ],
      );
    });
  }

  /// 按 LRU 裁剪单个作用域的译文缓存；未超上限时是 no-op。
  Future<void> pruneReaderTranslations({
    required String bookKey,
    required String engine,
    required String targetLanguage,
    int maxEntries = kReaderTranslationCacheMaxEntries,
  }) async {
    final int count =
        await (selectOnly(readerTranslationCache)
              ..addColumns(<Expression<Object>>[countAll()])
              ..where(
                readerTranslationCache.bookKey.equals(bookKey) &
                    readerTranslationCache.engine.equals(engine) &
                    readerTranslationCache.targetLanguage.equals(targetLanguage),
              ))
            .map((row) => row.read<int>(countAll()) ?? 0)
            .getSingle();
    if (count <= maxEntries) return;
    final int drop = count - (maxEntries ~/ 2);
    await customStatement(
      'DELETE FROM reader_translation_cache WHERE rowid IN ('
      'SELECT rowid FROM reader_translation_cache '
      'WHERE book_key = ? AND engine = ? AND target_language = ? '
      'ORDER BY updated_at ASC LIMIT ?)',
      <Object?>[bookKey, engine, targetLanguage, drop],
    );
  }

  /// 清掉某本书的全部译文缓存（换目标语言等场景）。
  Future<void> deleteReaderTranslations(String bookKey) async {
    await (delete(
      readerTranslationCache,
    )..where((t) => t.bookKey.equals(bookKey))).go();
  }
}
