import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'package:fushi/src/media/novel/online/lnreader_book_download.dart';
import 'package:fushi/src/media/novel/online/lnreader_download_resume.dart';
import 'package:fushi/src/media/novel/online/lnreader_manager.dart';
import 'package:fushi/src/media/novel/online/lnreader_models.dart';
import 'package:fushi/src/media/online/online_source_error_text.dart';
import 'package:fushi/utils.dart';
import 'package:fushi_engine/epub/book_title_conflict.dart';

/// 一次后台在线小说下载的可观察状态与任务参数。
///
/// 任务由全局单例 [LnReaderBackgroundDownload] 持有，不绑定作品详情页的
/// State：用户选定章节范围后即可退出页面、去读书或看视频，下载继续跑。
class LnReaderBackgroundDownloadState {
  LnReaderBackgroundDownloadState({
    required this.navigatorKey,
    required this.download,
    required this.plugin,
    required this.novel,
    required this.chapters,
    required this.onSucceeded,
  }) : title = novel.name,
       total = chapters.length;

  final GlobalKey<NavigatorState> navigatorKey;
  final LnReaderBookDownload download;
  final LnReaderInstalledPlugin plugin;
  final LnReaderNovel novel;
  final List<LnReaderChapter> chapters;
  final void Function(String bookKey) onSucceeded;

  final String title;
  final int total;
  int done = 0;
  bool building = false;
  bool cancelled = false;
}

/// 在线小说章节下载的全局后台队列。
///
/// 以前下载跑在 `LnReaderDownloadDialog` 的 State 里，配
/// `barrierDismissible: false` + `PopScope(canPop: false)`，用户点一下下载就被
/// 锁在页面里，遇到重复书名确认框叠上来时甚至只剩一层灰幕，看起来像卡死。
/// 现在下载与页面彻底解耦：支持**多本书连续加入队列**，按加入顺序串行下载
/// （网文站普遍限流，并发只会换来 429），页面只订阅进度。
class LnReaderBackgroundDownload extends ChangeNotifier {
  LnReaderBackgroundDownload._();

  static final LnReaderBackgroundDownload instance =
      LnReaderBackgroundDownload._();

  final List<LnReaderBackgroundDownloadState> _queue =
      <LnReaderBackgroundDownloadState>[];
  bool _running = false;

  LnReaderBackgroundDownloadState? get current =>
      _queue.isEmpty ? null : _queue.first;
  int get queuedCount => _queue.length;
  bool get isRunning => _running || _queue.isNotEmpty;

  /// 取消当前正在下载的那本；正在取的那一章会跑完，不留下半截数据。
  void cancel() {
    final LnReaderBackgroundDownloadState? state = current;
    if (state == null || state.cancelled) return;
    state.cancelled = true;
    notifyListeners();
  }

  /// 连同排队中的一并取消。
  void cancelAll() {
    if (_queue.isEmpty) return;
    for (final LnReaderBackgroundDownloadState state in _queue) {
      state.cancelled = true;
    }
    notifyListeners();
  }

  /// 加入下载队列并**立即返回**；多本书可连续点，不会互相顶掉。
  void start({
    required GlobalKey<NavigatorState> navigatorKey,
    required LnReaderBookDownload download,
    required LnReaderInstalledPlugin plugin,
    required LnReaderNovel novel,
    required List<LnReaderChapter> chapters,
    required void Function(String bookKey) onSucceeded,
  }) {
    final LnReaderBackgroundDownloadState state =
        LnReaderBackgroundDownloadState(
          navigatorKey: navigatorKey,
          download: download,
          plugin: plugin,
          novel: novel,
          chapters: chapters,
          onSucceeded: onSucceeded,
        );
    _queue.add(state);
    notifyListeners();
    FushiToast.show(
      msg: _running
          ? '《${novel.name}》已加入后台下载队列（第 ${_queue.length} 个）'
          : '已在后台开始下载《${novel.name}》（共 ${chapters.length} 章），可离开此页面',
      severity: ToastSeverity.info,
    );
    unawaited(_pump());
  }

  Future<void> _pump() async {
    if (_running || _queue.isEmpty) return;
    _running = true;
    final LnReaderBackgroundDownloadState state = _queue.first;
    try {
      await _run(state);
    } finally {
      if (identical(_queue.firstOrNull, state)) _queue.removeAt(0);
      _running = false;
      notifyListeners();
      if (_queue.isNotEmpty) unawaited(_pump());
    }
  }

  Future<void> _run(LnReaderBackgroundDownloadState state) async {
    try {
      final String bookKey = await state.download.run(
        plugin: state.plugin,
        novel: state.novel,
        chapters: state.chapters,
        policy: DuplicatePolicy.ask(
          (String proposedTitle) =>
              _askOnDuplicate(state.navigatorKey, proposedTitle),
        ),
        isCancelled: () => state.cancelled,
        onProgress: (int done, int total) {
          state.done = done;
          state.building = done >= total;
          notifyListeners();
        },
      );
      if (!state.cancelled) {
        state.onSucceeded(bookKey);
        FushiToast.show(
          msg: t.novel_download_done(title: state.novel.name),
          severity: ToastSeverity.success,
        );
      }
    } on LnReaderDownloadCancelled {
      FushiToast.show(
        msg:
            '${t.novel_download_cancelled}（已缓存 ${state.done}/${state.total} 章）',
      );
    } on DuplicateImportCancelledException {
      FushiToast.show(
        msg:
            '${t.novel_download_cancelled}（已缓存 ${state.done}/${state.total} 章）',
      );
    } on Object catch (error) {
      final String reason = error is LnReaderChapterDownloadException
          ? t.novel_download_failed(
              chapter: error.chapter.name,
              error: describeOnlineSourceError(error.cause),
            )
          : describeOnlineSourceError(error);
      FushiToast.show(
        msg: '$reason（已缓存 ${state.done}/${state.total} 章，点「继续下载」从断点续传）',
        severity: ToastSeverity.error,
      );
    }
  }

  Future<DuplicateChoice> _askOnDuplicate(
    GlobalKey<NavigatorState> navigatorKey,
    String proposedTitle,
  ) async {
    final BuildContext? ctx = navigatorKey.currentContext;
    if (ctx == null) return DuplicateChoice.cancel;
    final bool keep = await showFushiConfirmDialog(
      context: ctx,
      title: t.book_import_duplicate_title,
      message: t.book_import_duplicate_message(name: proposedTitle),
      cancelLabel: t.book_import_duplicate_cancel,
      confirmLabel: t.book_import_duplicate_keep,
    );
    return keep ? DuplicateChoice.suffix : DuplicateChoice.cancel;
  }
}

/// 作品详情页上的后台下载进度条：没有任务时零高度，有任务时显示当前进度、
/// 队列中剩余本数与取消入口。
class LnReaderDownloadProgressBanner extends StatelessWidget {
  const LnReaderDownloadProgressBanner({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: LnReaderBackgroundDownload.instance,
      builder: (BuildContext context, Widget? child) {
        final LnReaderBackgroundDownloadState? state =
            LnReaderBackgroundDownload.instance.current;
        if (state == null) return const SizedBox.shrink();
        final int waiting = LnReaderBackgroundDownload.instance.queuedCount - 1;
        final double progress = state.total == 0
            ? 0
            : (state.done / state.total).clamp(0.0, 1.0);
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '${state.building ? '${state.title} · 正在整理成书…' : '${state.title} · 后台下载 ${state.done}/${state.total}'}'
                          '${waiting > 0 ? ' · 排队 $waiting 本' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (waiting > 0)
                        TextButton(
                          onPressed:
                              LnReaderBackgroundDownload.instance.cancelAll,
                          child: Text('取消全部'),
                        ),
                      TextButton(
                        onPressed: state.cancelled
                            ? null
                            : LnReaderBackgroundDownload.instance.cancel,
                        child: Text(state.cancelled ? t.dialog_cancel : '取消'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  FushiLinearProgressIndicator(
                    value: state.building ? null : progress,
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 作品详情页上的断点状态条：上次下载到一半取消 / 失败时，常驻显示
/// 「已缓存 X/Y 章」并给一键「继续下载」入口，不用再猜下到哪里了。
class LnReaderResumeStatusBanner extends StatefulWidget {
  const LnReaderResumeStatusBanner({
    required this.manager,
    required this.plugin,
    required this.novel,
    required this.onResume,
    super.key,
  });

  final LnReaderManager manager;
  final LnReaderInstalledPlugin plugin;
  final LnReaderNovel novel;
  final void Function(int cachedCount, List<String> chapterPaths) onResume;

  @override
  State<LnReaderResumeStatusBanner> createState() =>
      _LnReaderResumeStatusBannerState();
}

class _LnReaderResumeStatusBannerState
    extends State<LnReaderResumeStatusBanner> {
  LnReaderResumeInfo? _info;
  int _cached = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    LnReaderBackgroundDownload.instance.addListener(_onQueueChanged);
  }

  @override
  void dispose() {
    LnReaderBackgroundDownload.instance.removeListener(_onQueueChanged);
    super.dispose();
  }

  void _onQueueChanged() {
    if (!LnReaderBackgroundDownload.instance.isRunning) unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final Directory dir = LnReaderDownloadResume.dirFor(
      widget.manager.rootDirectory,
      widget.plugin.id,
      widget.novel.path,
    );
    final LnReaderResumeInfo? info = await LnReaderDownloadResume.read(dir);
    final int cached =
        info != null &&
            info.matches(
              widget.plugin.id,
              widget.novel.path,
              widget.novel.chapters,
            )
        ? await LnReaderDownloadResume.cachedCount(dir)
        : 0;
    if (!mounted) return;
    setState(() {
      _info = cached > 0 ? info : null;
      _cached = cached;
    });
  }

  @override
  Widget build(BuildContext context) {
    final LnReaderResumeInfo? info = _info;
    if (info == null || _cached <= 0) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Card(
        child: ListTile(
          dense: true,
          title: Text('已缓存 $_cached/${info.chapterPaths.length} 章'),
          subtitle: const Text('下次下载自动跳过已缓存章节，从断点继续'),
          trailing: FushiOutlinedButton(
            size: FushiButtonSize.s,
            onPressed: () => widget.onResume(_cached, info.chapterPaths),
            child: const Text('继续下载'),
          ),
        ),
      ),
    );
  }
}
