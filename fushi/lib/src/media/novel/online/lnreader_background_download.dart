import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:fushi/src/media/novel/online/lnreader_book_download.dart';
import 'package:fushi/src/media/novel/online/lnreader_models.dart';
import 'package:fushi/src/media/online/online_source_error_text.dart';
import 'package:fushi/utils.dart';
import 'package:fushi_engine/epub/book_title_conflict.dart';

/// 一次后台在线小说下载的可观察状态。
///
/// 任务由全局单例 [LnReaderBackgroundDownload] 持有，不绑定作品详情页的
/// State：用户选定章节范围后即可退出页面、去读书或看视频，下载继续跑。
class LnReaderBackgroundDownloadState {
  LnReaderBackgroundDownloadState({required this.title, required this.total});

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
/// 现在下载与页面彻底解耦：任务在全局跑，页面只订阅进度。
class LnReaderBackgroundDownload extends ChangeNotifier {
  LnReaderBackgroundDownload._();

  static final LnReaderBackgroundDownload instance =
      LnReaderBackgroundDownload._();

  LnReaderBackgroundDownloadState? _current;
  LnReaderBackgroundDownloadState? get current => _current;
  bool get isRunning => _current != null;

  void cancel() {
    final LnReaderBackgroundDownloadState? state = _current;
    if (state == null || state.cancelled) return;
    state.cancelled = true;
    notifyListeners();
  }

  void start({
    required GlobalKey<NavigatorState> navigatorKey,
    required LnReaderBookDownload download,
    required LnReaderInstalledPlugin plugin,
    required LnReaderNovel novel,
    required List<LnReaderChapter> chapters,
    required void Function(String bookKey) onSucceeded,
  }) {
    if (_current != null) {
      FushiToast.show(
        msg: '已有后台小说下载进行中（${_current!.done}/${_current!.total}）',
        severity: ToastSeverity.info,
      );
      return;
    }
    final LnReaderBackgroundDownloadState state =
        LnReaderBackgroundDownloadState(
          title: novel.name,
          total: chapters.length,
        );
    _current = state;
    notifyListeners();
    FushiToast.show(
      msg: '已在后台开始下载《${novel.name}》（共 ${chapters.length} 章），可离开此页面',
      severity: ToastSeverity.info,
    );
    unawaited(
      _run(
        state: state,
        navigatorKey: navigatorKey,
        download: download,
        plugin: plugin,
        novel: novel,
        chapters: chapters,
        onSucceeded: onSucceeded,
      ),
    );
  }

  Future<void> _run({
    required LnReaderBackgroundDownloadState state,
    required GlobalKey<NavigatorState> navigatorKey,
    required LnReaderBookDownload download,
    required LnReaderInstalledPlugin plugin,
    required LnReaderNovel novel,
    required List<LnReaderChapter> chapters,
    required void Function(String bookKey) onSucceeded,
  }) async {
    try {
      final String bookKey = await download.run(
        plugin: plugin,
        novel: novel,
        chapters: chapters,
        policy: DuplicatePolicy.ask(
          (String proposedTitle) =>
              _askOnDuplicate(navigatorKey, proposedTitle),
        ),
        isCancelled: () => state.cancelled,
        onProgress: (int done, int total) {
          state.done = done;
          state.building = done >= total;
          notifyListeners();
        },
      );
      if (!state.cancelled) {
        onSucceeded(bookKey);
        FushiToast.show(
          msg: t.novel_download_done(title: novel.name),
          severity: ToastSeverity.success,
        );
      }
    } on LnReaderDownloadCancelled {
      FushiToast.show(msg: t.novel_download_cancelled);
    } on DuplicateImportCancelledException {
      FushiToast.show(msg: t.novel_download_cancelled);
    } on Object catch (error) {
      final String message = error is LnReaderChapterDownloadException
          ? t.novel_download_failed(
              chapter: error.chapter.name,
              error: describeOnlineSourceError(error.cause),
            )
          : describeOnlineSourceError(error);
      FushiToast.show(msg: message, severity: ToastSeverity.error);
    } finally {
      if (identical(_current, state)) {
        _current = null;
        notifyListeners();
      }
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

/// 作品详情页上的后台下载进度条：没有任务时零高度，有任务时显示进度与取消。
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
                          state.building
                              ? '${state.title} · 正在整理成书…'
                              : '${state.title} · 后台下载 ${state.done}/${state.total}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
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
