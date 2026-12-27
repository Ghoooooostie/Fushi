import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:fushi/src/media/manga/extension_catalog_controls.dart';
import 'package:fushi/src/models/app_model.dart';
import 'package:fushi/utils.dart';

/// 一次后台批量扩展下载任务的可观察状态。
///
/// 任务本身由全局单例 [ExtensionBackgroundDownloads] 持有，**不绑定任何页面
/// State**：用户点完批量安装就可以退出扩展页、去读书或看视频，下载继续跑。
class ExtensionBackgroundTask {
  ExtensionBackgroundTask({
    required this.title,
    required this.total,
    required this.firstName,
  });

  final String title;
  final int total;
  String firstName;
  int done = 0;
  bool cancelled = false;
}

/// 全局后台扩展下载队列（一次只跑一个，避免多批同时抢网络与磁盘）。
///
/// 之所以不再用 [runExtensionBulkWithProgress] 的模态进度框：那个对话框
/// `barrierDismissible: false`，把用户强行按在扩展页直到整批跑完；而 LNReader
/// 插件是逐个同步拉 GitHub Raw 的 JS，一个慢就能拖住整批好几分钟。
class ExtensionBackgroundDownloads extends ChangeNotifier {
  ExtensionBackgroundDownloads._();

  static final ExtensionBackgroundDownloads instance =
      ExtensionBackgroundDownloads._();

  ExtensionBackgroundTask? _current;
  ExtensionBackgroundTask? get current => _current;
  bool get isRunning => _current != null;

  /// 置位取消闸门。正在下载的那一条会跑完（不留下半截 JS / APK），
  /// 其余条目不再开始。
  void cancel() {
    final ExtensionBackgroundTask? task = _current;
    if (task == null || task.cancelled) return;
    task.cancelled = true;
    notifyListeners();
  }

  /// 启动后台批量任务并**立即返回**；调用方不要 await 下载本身。
  ///
  /// 已有任务在跑时只弹提示，不重复启动第二份队列。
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
    final ExtensionBackgroundTask? existing = _current;
    if (existing != null) {
      _snack(
        navigatorKey,
        '已有扩展下载任务进行中（${existing.done}/${existing.total}），'
        '完成后再试',
      );
      return;
    }
    final ExtensionBackgroundTask task = ExtensionBackgroundTask(
      title: title,
      total: total,
      firstName: firstName,
    );
    _current = task;
    notifyListeners();
    _snack(navigatorKey, '已在后台开始「$title」（共 $total 个），可离开此页面');
    unawaited(
      _execute<R>(
        task: task,
        navigatorKey: navigatorKey,
        run: run,
        summaryText: summaryText,
        failures: failures,
      ),
    );
  }

  Future<void> _execute<R>({
    required ExtensionBackgroundTask task,
    required GlobalKey<NavigatorState> navigatorKey,
    required Future<R> Function(
      void Function(int done, int total, String name) onProgress,
      bool Function() isCancelled,
    )
    run,
    required String Function(R report) summaryText,
    Map<String, String> Function(R report)? failures,
  }) async {
    try {
      final R report = await run((int done, int total, String name) {
        if (task.cancelled) return;
        task.done = done;
        task.firstName = name;
        notifyListeners();
      }, () => task.cancelled);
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
                    final BuildContext? ctx = navigatorKey.currentContext;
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
    } finally {
      if (identical(_current, task)) {
        _current = null;
        notifyListeners();
      }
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

/// 扩展页共用的后台下载进度条：没有任务时零高度，有任务时显示进度与「取消」。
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
                          ' · ${task.firstName}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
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
