import 'package:flutter_ci_tools/flutter_ci_tools.dart';

import '../actions/feishu_build_notify_action.dart';

/// Standalone context for the android_test pipeline — uses its own dev-only
/// credentials separate from the main app config.
class AndroidTestContext extends PipelineContext {
  AndroidTestContext({List<String> args = const []})
      : super(
          appName: 'testAppName',
          seedBuildNumber: 10000,
          rawArgs: args,
        );

  final String pgyerApiKey = '1540c89d7f12ade530a14ac4adf9caa2';
  // MessageBus Bot Webhook
  final String feishuWebhookUrl =
      'https://open.feishu.cn/open-apis/bot/v2/hook/82ab0b57-f8c9-493f-a69d-575271f12bfd';
}

class AndroidTestPipeline extends Pipeline {
  @override
  PipelineContext createContext(List<String> args) =>
      AndroidTestContext(args: args);

  @override
  String get description => 'android 测试环境版本构建，用于开发期间调试脚本的功能';

  @override
  String get help => 'android-only test pipeline';

  @override
  Future<void> body() async {
    final ctx = context as AndroidTestContext;

    await runAction(ResolveBuildVersionAction());
    await runAction(CheckGitStatusAction());
    await runAction(CleanProjectAction());

    await runAction(BuildAndroidAction(
      envName: 'test',
      buildType: AndroidBuildType.apk,
    ));
    await runAction(PgyerUploadAction(
      apiKey: ctx.pgyerApiKey,
    ));
    await runAction(FeishuBuildNotifyAction(
      webhookUrl: ctx.feishuWebhookUrl,
      target: 'Pgyer',
      downloadKeyAndroid: ContextKeys.pgyerDownloadUrl,
    ));

    await runAction(PushBuildTagAction());
  }
  // @override
  // Future<void> afterBuild() => runAction(RestoreWorkspaceAction());
}
