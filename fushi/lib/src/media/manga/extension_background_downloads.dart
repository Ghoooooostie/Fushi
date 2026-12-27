import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:fushi/src/media/manga/extension_catalog_controls.dart';
import 'package:fushi/src/models/app_model.dart';
import 'package:fushi/utils.dart';

/// 一次后台批量扩展下载任务的可观察状态与执行体。
///
/// 任务本身由全局单例 [ExtensionBackgroundDownloads] 持有，**不绑定任何页面
/// State**：用户点完批量安装就可以退出扩展页、去读书或看视频，下载继续跑。
class ExtensionBackgroundTask {
  ExtensionBackgroundTask({
    required this.navigatorKey,
    required this.title,
    required this.total,
    required this.firstName,
    required this.execute,
  });

  final GlobalKey<NavigatorState> navigatorKey;
  final String title;
  final int total;
  String firstName;
  int done = 0;
  bool cancelled = false;

  final Future<void> Function(
    void Function(int done, int total, String name) onProgress,
    bool Function() isCancelled,
  )
  execute;
}

/// 全局后台扩展下载队列：支持多批任务按加入顺序串行执行。
///
/// 之所以不再用 [runExtensionBulkWithProgress] 的模态进度框：那个对话框
/// `barrierDismissible: false`，把用户强行按在扩展页直到整批跑完；而 LNReader
/// 插件是逐个同步拉 GitHub Raw 的 JS，一个慢就能拖住整批好几分钟。
/// 串行而非并发是为了不把上游仓库和站点打爆（并发只换来 429 / 连接超时）。
class ExtensionBackgroundDownloads extends ChangeNotifier {
  ExtensionBackgroundDownloads._();

  static final ExtensionBackgroundDownloads instance =
      ExtensionBackgroundDownloads._();

  final List<ExtensionBackgroundTask> _queue = <ExtensionBackgroundTask>[];
  bool _running = false;

  ExtensionBackgroundTask? get current => _queue.isEmpty ? null : _queue.first;
  int get queuedCount => _queue.length;
  bool get isRunning => _running || _queue.isNotEmpty;

  /// 置位当前任务取消闸门。正在下载的那一条会跑完（不留下半截 JS / APK），
  /// 其余条目不再开始。
  void cancel() {
    final ExtensionBackgroundTask? task = current;
    if (task == null || task.cancelled) return;
    task.cancelled = true;
    notifyListeners();
  }

  /// 连同排队中的一并取消。
  void cancelAll() {
    if (_queue.isEmpty) return;
    for (final ExtensionBackgroundTask task in _queue) {
      task.cancelled = true;
    }
    notifyListeners();
  }

  /// 加入后台下载队列并**立即返回**；多批任务可连续添加，不会互相顶掉。
  void start<R>({
    required GlobalKey<NavigatorState> navigatorKey,
    required String title,
    required int total,
    required String firstName,
    required Future<R> Function(
      void Function(int done, int total, String name) onProgress,
      bool Function() isCancelled,
    )
    run,
    required String Function(R report) summaryText,
    Map<String, String> Function(R report)? failures,
  }) {
    late final ExtensionBackgroundTask task;
    task = ExtensionBackgroundTask(
      navigatorKey: navigatorKey,
      title: title,
      total: total,
      firstName: firstName,
      execute:
          (
            void Function(int, int, String) onProgress,
            bool Function() isCancelled,
          ) async {
            try {
              final R report = await run(onProgress, isCancelled);
              if (task.cancelled) {
                _snack(
                  navigatorKey,
                  '已取消「${task.title}」（已完成 ${task.done}/${task.total}）',
                );
              } else {
                final Map<String, String> failed =
                    failures?.call(report) ?? const <String, String>{};
                _snack(
                  navigatorKey,
                  summaryText(report),
                  action: failed.isEmpty
                      ? null
                      : SnackBarAction(
                          label: '详情',
                          onPressed: () {
                            final BuildContext? ctx =
                                navigatorKey.currentContext;
                            if (ctx == null) return;
                            unawaited(
                              showExtensionBulkReport(
                                ctx,
                                title: task.title,
                                summary: summaryText(report),
                                failures: failed,
                              ),
                            );
                          },
                        ),
                );
              }
            } on Object catch (error) {
              _snack(navigatorKey, '「${task.title}」后台下载出错：$error');
            }
          },
    );
    _queue.add(task);
    notifyListeners();
    _snack(
      navigatorKey,
      _running
          ? '「$title」已加入后台下载队列（第 ${_queue.length} 个）'
          : '已在后台开始「$title」（共 $total 个），可离开此页面',
    );
    unawaited(_pump());
  }

  Future<void> _pump() async {
    if (_running || _queue.isEmpty) return;
    _running = true;
    final ExtensionBackgroundTask task = _queue.first;
    try {
      await task.execute((int done, int total, String name) {
        if (task.cancelled) return;
        task.done = done;
        task.firstName = name;
        notifyListeners();
      }, () => task.cancelled);
    } finally {
      if (identical(_queue.firstOrNull, task)) _queue.removeAt(0);
      _running = false;
      notifyListeners();
      if (_queue.isNotEmpty) unawaited(_pump());
    }
  }

  static void _snack(
    GlobalKey<NavigatorState> navigatorKey,
    String message, {
    SnackBarAction? action,
  }) {
    final BuildContext? ctx = navigatorKey.currentContext;
    if (ctx == null) return;
    ScaffoldMessenger.maybeOf(
      ctx,
    )?.showSnackBar(FushiSnackBar(content: Text(message), action: action));
  }
}

/// 扩展页共用的后台下载进度条：没有任务时零高度，有任务时显示当前进度、
/// 排队批数与取消入口。
///
/// 用 [ListenableBuilder] 订阅全局队列，退出页面也不会打断任务；回到任意扩展页
/// 都能看到当前进度。
class ExtensionBackgroundProgressBanner extends StatelessWidget {
  const ExtensionBackgroundProgressBanner({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: ExtensionBackgroundDownloads.instance,
      builder: (BuildContext context, Widget? child) {
        final ExtensionBackgroundTask? task =
            ExtensionBackgroundDownloads.instance.current;
        if (task == null) return const SizedBox.shrink();
        final int waiting =
            ExtensionBackgroundDownloads.instance.queuedCount - 1;
        final double progress = task.total == 0
            ? 0
            : (task.done / task.total).clamp(0.0, 1.0);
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
                          '${task.title}（后台 ${task.done}/${task.total}）'
                          ' · ${task.firstName}'
                          '${waiting > 0 ? ' · 排队 $waiting 批' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (waiting > 0)
                        TextButton(
                          onPressed:
                              ExtensionBackgroundDownloads.instance.cancelAll,
                          child: Text('取消全部'),
                        ),
                      TextButton(
                        onPressed: task.cancelled
                            ? null
                            : ExtensionBackgroundDownloads.instance.cancel,
                        child: Text(task.cancelled ? t.dialog_cancel : '取消'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  FushiLinearProgressIndicator(value: progress),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 从任意扩展页的 [BuildContext] 取全局 navigatorKey，供后台完成后弹提示。
GlobalKey<NavigatorState> extensionBackgroundNavigatorKey(
  BuildContext context,
) => ProviderScope.containerOf(
  context,
  listen: false,
).read(appProvider).navigatorKey;

/// 批量动作的后台入口：与 [runExtensionBulkWithProgress] 同签名，但不弹模态框、
/// 不阻塞页面。失败详情通过完成提示里的「详情」按钮查看。
void runExtensionBulkInBackground<R>(
  BuildContext context, {
  required String title,
  required int total,
  required String firstName,
  required Future<R> Function(
    void Function(int done, int total, String name) onProgress,
    bool Function() isCancelled,
  )
  run,
  required String Function(R report) summaryText,
  Map<String, String> Function(R report)? failures,
}) {
  ExtensionBackgroundDownloads.instance.start<R>(
    navigatorKey: extensionBackgroundNavigatorKey(context),
    title: title,
    total: total,
    firstName: firstName,
    run: run,
    summaryText: summaryText,
    failures: failures,
  );
}
