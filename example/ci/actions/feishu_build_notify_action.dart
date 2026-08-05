import 'package:flutter_ci_tools/flutter_ci_tools.dart';

/// Sends the standard "new build" message to Feishu.
///
/// **这不是 `flutter_ci_tools` 提供的 Action，是本示例项目自己实现的。** 库只提供
/// [FeishuNotifyAction]（负责发送、超时、重试、失败不影响构建），消息正文长什么样
/// 由使用者覆写 [FeishuNotifyAction.buildMessage] 自己决定。把这个文件抄进自己的
/// 项目，然后按团队口味改模板即可。
///
/// Reads `context.buildName`, `ContextKeys.buildNumber` from the context bag,
/// and `context.git` to format the message text. Requires
/// `ResolveBuildVersionAction` earlier in the pipeline body.
///
/// Download URLs are read from the context KV bag via [downloadKeyAndroid] /
/// [downloadKeyIos] and printed with a platform label. A key that is `null`,
/// or whose value is absent/empty, simply drops that line; when neither
/// platform has a URL the whole download block is omitted.
class FeishuBuildNotifyAction extends FeishuNotifyAction {
  /// Creates a Feishu build notification action.
  ///
  /// [webhookUrl] is the Feishu bot webhook URL.
  /// [target] labels the deploy destination in the message title, e.g.
  /// `'Pgyer'`, `'Google Play'`. Purely cosmetic — it does not affect what
  /// gets uploaded where.
  /// [downloadKeyAndroid] / [downloadKeyIos] are the context keys holding each
  /// platform's download URL; `null` omits that line.
  /// [maxAttempts] / [retryDelay] behave as on [FeishuNotifyAction];
  /// see it for the resulting worst-case duration.
  /// [httpPoster] overrides the default [HttpPoster] for testing.
  FeishuBuildNotifyAction({
    required super.webhookUrl,
    required this.target,
    this.downloadKeyAndroid,
    this.downloadKeyIos,
    super.maxAttempts,
    super.retryDelay,
    super.httpPoster,
  });

  /// Deploy destination label shown in the message title, e.g. `'Pgyer'`.
  final String target;

  /// Context key holding the Android download URL, e.g.
  /// [ContextKeys.pgyerDownloadUrl]. `null` omits the Android line.
  final String? downloadKeyAndroid;

  /// Context key holding the iOS download URL. `null` omits the iOS line.
  final String? downloadKeyIos;

  @override
  String get name => 'Send Feishu Build Notification';

  @override
  Future<String> buildMessage(PipelineContext context) async {
    const sep = '──────────────────────────';
    final git = context.git;
    final branch = await git.getBranch();
    final gitUser = await git.getCurrentUser();
    final gitHash = await git.getShortHash();
    final recentCommits = await git.getRecentCommits(count: 15);
    final commitBody = await git.getLatestCommitBody();
    final lines = <String>[
      '🚀 ${context.appName} 新版本 ${context.get<int>(ContextKeys.buildNumber)} ($target)',
      'branch: $branch  by: $gitUser',
      sep,
      'versionName: ${context.buildName}',
      'versionCode: ${context.get<int>(ContextKeys.buildNumber)}',
      'git_hash:    $gitHash',
    ];
    final androidUrl = _urlFor(context, downloadKeyAndroid);
    final iosUrl = _urlFor(context, downloadKeyIos);
    if (androidUrl != null || iosUrl != null) {
      lines
        ..add(sep)
        ..add('🔗 下载:');
      if (androidUrl != null) lines.add('  Android: $androidUrl');
      if (iosUrl != null) lines.add('  iOS: $iosUrl');
    }
    lines
      ..add(sep)
      ..add('最近提交:')
      ..add(recentCommits);
    if (commitBody.isNotEmpty) {
      lines
        ..add(sep)
        ..add('版本说明:')
        ..add(commitBody);
    }
    return lines.join('\n');
  }

  /// key 没传、bag 里没值、值是空串 —— 都当作「没有这个平台的链接」。
  /// 通知是旁路，缺一个链接不该让构建失败，所以用 `tryGet` 而非 `get`。
  String? _urlFor(PipelineContext context, String? key) {
    if (key == null) return null;
    final url = context.tryGet<String>(key);
    return (url == null || url.isEmpty) ? null : url;
  }
}
