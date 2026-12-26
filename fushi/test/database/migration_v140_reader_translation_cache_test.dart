import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fushi_core/fushi_core.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

/// v140：阅读器段落对照译文持久化缓存 `reader_translation_cache`。
/// 让章节预取产物与用户已读译文跨章、跨会话保留，回翻可反复查看。
void main() {
  Future<String> createDbAt(Directory directory) async {
    final String path = '${directory.path}/test.db';
    final FushiDatabase db = FushiDatabase.atFile(path, isMainProcess: false);
    await db.customSelect('SELECT 1').get();
    await db.close();
    return path;
  }

  test('v139 → v140 建表、幂等，并按作用域读写与 LRU 裁剪', () async {
    final Directory directory = Directory.systemTemp.createTempSync('rt140');
    addTearDown(() => directory.deleteSync(recursive: true));
    final String path = await createDbAt(directory);

    // 退回 v139 形态：表不存在，user_version 停在 139。
    final sqlite.Database raw = sqlite.sqlite3.open(path);
    raw.execute('DROP TABLE reader_translation_cache');
    raw.execute('PRAGMA user_version = 139');
    raw.dispose();

    final FushiDatabase db = FushiDatabase.atFile(path, isMainProcess: false);
    addTearDown(db.close);
    await db.customSelect('SELECT 1').get();
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle())
          .read<int>('user_version'),
      140,
    );

    await db.upsertReaderTranslations(
      bookKey: 'book-1',
      engine: 'llm',
      targetLanguage: 'zh',
      entries: <String, String>{'A': '译A', 'B': '译B'},
      updatedAt: 1000,
    );
    await db.upsertReaderTranslation(
      bookKey: 'book-1',
      engine: 'llm',
      targetLanguage: 'zh',
      sourceKey: 'A',
      translatedText: '译A-新',
      updatedAt: 2000,
    );

    expect(
      await db.loadReaderTranslations(
        bookKey: 'book-1',
        engine: 'llm',
        targetLanguage: 'zh',
      ),
      <String, String>{'A': '译A-新', 'B': '译B'},
    );
    // 换引擎 / 换语言天然隔离。
    expect(
      await db.loadReaderTranslations(
        bookKey: 'book-1',
        engine: 'caiyun',
        targetLanguage: 'zh',
      ),
      isEmpty,
    );

    await db.upsertReaderTranslations(
      bookKey: 'book-1',
      engine: 'llm',
      targetLanguage: 'zh',
      entries: <String, String>{
        for (int i = 0; i < 10; i++) 'extra-$i': '译$i',
      },
      updatedAt: 3000,
    );
    await db.pruneReaderTranslations(
      bookKey: 'book-1',
      engine: 'llm',
      targetLanguage: 'zh',
      maxEntries: 6,
    );
    final Map<String, String> pruned = await db.loadReaderTranslations(
      bookKey: 'book-1',
      engine: 'llm',
      targetLanguage: 'zh',
    );
    expect(pruned.length, 3, reason: '上限 6 时丢最旧一半，留 3 条');
    expect(pruned.containsKey('A'), isFalse);
    expect(pruned.containsKey('extra-9'), isTrue);

    await db.deleteReaderTranslations('book-1');
    expect(
      await db.loadReaderTranslations(
        bookKey: 'book-1',
        engine: 'llm',
        targetLanguage: 'zh',
      ),
      isEmpty,
    );
  });
}
