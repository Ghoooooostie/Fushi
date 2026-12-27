import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'package:fushi/src/media/novel/online/lnreader_epub_assembler.dart';
import 'package:fushi/src/media/novel/online/lnreader_models.dart';

/// 一部网文下载任务的断点元数据。
///
/// 与所选章节路径列表一起校验：若站点目录在两次下载之间变了，就放弃旧缓存
/// 重新抓，避免把旧章节和新章节拼进同一本书。
class LnReaderResumeInfo {
  const LnReaderResumeInfo({
    required this.pluginId,
    required this.novelPath,
    required this.novelName,
    required this.chapterPaths,
    required this.updatedAt,
  });

  final String pluginId;
  final String novelPath;
  final String novelName;
  final List<String> chapterPaths;
  final int updatedAt;

  bool matches(
    String pluginId,
    String novelPath,
    List<LnReaderChapter> chapters,
  ) {
    if (this.pluginId != pluginId || this.novelPath != novelPath) return false;
    if (chapterPaths.length != chapters.length) return false;
    for (int i = 0; i < chapters.length; i++) {
      if (chapterPaths[i] != chapters[i].path) return false;
    }
    return true;
  }
}

/// 在线小说下载的逐章断点暂存。
///
/// 每抓完一章就原子落盘一份 JSON（含 XHTML 正文与插图 base64），中途取消、
/// 失败或杀进程都不会丢；下次点下载只补抓没落盘的章节。入库成功后清掉暂存。
class LnReaderDownloadResume {
  const LnReaderDownloadResume._();

  static const String _metaFile = 'meta.json';
  static const String _chaptersDir = 'chapters';

  /// 稳定目录名：只由插件 id + 作品路径决定，与书名、章节范围变化无关。
  static String keyFor(String pluginId, String novelPath) {
    final Digest digest = sha256.convert(utf8.encode('$pluginId|$novelPath'));
    return digest.toString().substring(0, 24);
  }

  static Directory dirFor(Directory root, String pluginId, String novelPath) =>
      Directory(p.join(root.path, 'downloads', keyFor(pluginId, novelPath)));

  static File _meta(Directory dir) => File(p.join(dir.path, _metaFile));
  static Directory _chapters(Directory dir) =>
      Directory(p.join(dir.path, _chaptersDir));
  static File _chapter(Directory dir, int index) =>
      File(p.join(_chapters(dir).path, '$index.json'));

  static Future<LnReaderResumeInfo?> read(Directory dir) async {
    try {
      final File file = _meta(dir);
      if (!await file.exists()) return null;
      final Object? decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, Object?>) return null;
      final String pluginId = (decoded['pluginId'] ?? '').toString();
      final String novelPath = (decoded['novelPath'] ?? '').toString();
      final Object? paths = decoded['chapterPaths'];
      if (pluginId.isEmpty || novelPath.isEmpty || paths is! List) return null;
      return LnReaderResumeInfo(
        pluginId: pluginId,
        novelPath: novelPath,
        novelName: (decoded['novelName'] ?? '').toString(),
        chapterPaths: <String>[for (final Object? item in paths) '$item'],
        updatedAt: (decoded['updatedAt'] as num?)?.toInt() ?? 0,
      );
    } on Object {
      return null;
    }
  }

  static Future<void> writeMeta({
    required Directory dir,
    required String pluginId,
    required String novelPath,
    required String novelName,
    required List<String> chapterPaths,
  }) async {
    await _chapters(dir).create(recursive: true);
    await _writeAtomically(
      _meta(dir),
      jsonEncode(<String, Object?>{
        'pluginId': pluginId,
        'novelPath': novelPath,
        'novelName': novelName,
        'chapterPaths': chapterPaths,
        'updatedAt': DateTime.now().millisecondsSinceEpoch,
      }),
    );
  }

  static Future<void> writeChapter(
    Directory dir,
    int index,
    LnReaderEpubChapter chapter,
  ) async {
    await _chapters(dir).create(recursive: true);
    await _writeAtomically(
      _chapter(dir, index),
      jsonEncode(<String, Object?>{
        'title': chapter.title,
        'xhtmlBody': chapter.xhtmlBody,
        'images': <Object?>[
          for (final LnReaderEpubImage image in chapter.images)
            <String, Object?>{
              'fileName': image.fileName,
              'mediaType': image.mediaType,
              'bytesBase64': base64Encode(image.bytes),
            },
        ],
      }),
    );
  }

  static Future<LnReaderEpubChapter?> readChapter(
    Directory dir,
    int index,
  ) async {
    try {
      final File file = _chapter(dir, index);
      if (!await file.exists()) return null;
      final Object? decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, Object?>) return null;
      final Object? images = decoded['images'];
      return (
        title: (decoded['title'] ?? '').toString(),
        xhtmlBody: (decoded['xhtmlBody'] ?? '').toString(),
        images: images is List
            ? <LnReaderEpubImage>[
                for (final Object? item in images)
                  if (item is Map<String, Object?>)
                    (
                      fileName: (item['fileName'] ?? '').toString(),
                      mediaType: (item['mediaType'] ?? '').toString(),
                      bytes: base64Decode(
                        (item['bytesBase64'] ?? '').toString(),
                      ),
                    ),
              ]
            : <LnReaderEpubImage>[],
      );
    } on Object {
      // 单个缓存文件损坏：当作这一章没缓存，补抓即可，不拖垮整次续传。
      return null;
    }
  }

  /// 已落盘章节数（与 meta 的章节路径列表一致时才有意义）。
  static Future<int> cachedCount(Directory dir) async {
    try {
      final Directory chapters = _chapters(dir);
      if (!await chapters.exists()) return 0;
      int count = 0;
      await for (final FileSystemEntity entity in chapters.list()) {
        if (entity is File && entity.path.endsWith('.json')) count++;
      }
      return count;
    } on Object {
      return 0;
    }
  }

  static Future<void> clear(Directory dir) async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } on Object {
      // 清理失败不影响已入库的书，下次续传时会用新 meta 覆盖旧缓存。
    }
  }

  static Future<void> _writeAtomically(File target, String content) async {
    final File part = File('${target.path}.part');
    await part.writeAsString(content);
    if (await target.exists()) await target.delete();
    await part.rename(target.path);
  }
}
