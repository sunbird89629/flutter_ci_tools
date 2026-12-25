import 'dart:async';
import 'dart:io';

import 'package:flutter_ci_tools/src/actions/feishu_notify_action.dart';
import 'package:flutter_ci_tools/src/context_keys.dart';
import 'package:flutter_ci_tools/src/pipeline_context.dart';
import 'package:flutter_ci_tools/src/utils/exceptions.dart';
import 'package:flutter_ci_tools/src/utils/http_poster.dart';
import 'package:test/test.dart';

class _FakeHttpPoster implements HttpPoster {
  _FakeHttpPoster({this.results = const []});

  /// 依次返回的结果；用完后重复最后一个。空列表表示一律返回 200。
  /// 元素是 [HttpResponse] 时按响应返回，是 [Object] 异常时抛出。
  final List<Object> results;

  int calls = 0;
  Uri? lastUrl;
  Object? lastBody;
  Duration? lastConnectTimeout;
  Duration? lastTimeout;

  @override
  Future<HttpResponse> postJson(
    Uri url,
    Object body, {
    Duration connectTimeout = const Duration(seconds: 5),
    Duration timeout = const Duration(seconds: 15),
  }) async {
    lastUrl = url;
    lastBody = body;
    lastConnectTimeout = connectTimeout;
    lastTimeout = timeout;
    final index = calls;
    calls++;
    if (results.isEmpty) {
      return const HttpResponse(statusCode: 200, body: '{"code":0}');
    }
    final result = results[index < results.length ? index : results.length - 1];
    if (result is HttpResponse) return result;
    throw result;
  }
}

PipelineContext _context() =>
    PipelineContext(appName: 'TestApp', seedBuildNumber: 1000);

FeishuNotifyAction _action(
  _FakeHttpPoster http, {
  int maxAttempts = 3,
  String url = 'https://open.feishu.cn/hook',
}) =>
    FeishuNotifyAction(
      webhookUrl: url,
      message: 'hello world',
      maxAttempts: maxAttempts,
      retryDelay: Duration.zero,
      httpPoster: http,
    );

/// 使用者自定义通知的最小形态：只覆写 [FeishuNotifyAction.buildMessage]，
/// 正文从 context 拼出来。库里不再内置这样的模板 Action，但这个扩展点必须好用。
class _TemplateNotifyAction extends FeishuNotifyAction {
  _TemplateNotifyAction({
    required super.webhookUrl,
    super.maxAttempts,
    super.retryDelay,
    super.httpPoster,
  });

  @override
  String get name => 'Send Custom Build Notification';

  @override
  Future<String> buildMessage(PipelineContext context) async =>
      '${context.appName} #${context.get<int>(ContextKeys.buildNumber)}';
}

void main() {
  test('FeishuNotifyAction posts the given message to the configured webhook',
      () async {
    final http = _FakeHttpPoster();
    final action = _action(http);

    await action.run(_context());

    expect(action.name, 'Send Feishu Notification');
    expect(http.lastUrl, Uri.parse('https://open.feishu.cn/hook'));
    expect(http.lastBody, {
      'msg_type': 'text',
      'content': {'text': 'hello world'},
    });
    expect(http.calls, 1, reason: '成功时不该重试');
  });

  test('带上超时，避免挑中坏节点后干等', () async {
    final http = _FakeHttpPoster();

    await _action(http).run(_context());

    expect(http.lastConnectTimeout, const Duration(seconds: 5));
    expect(http.lastTimeout, const Duration(seconds: 15));
  });

  test('网络异常与超时都当成可重试的失败，不外抛', () async {
    for (final error in [
      const SocketException('connection timed out'),
      TimeoutException('too slow'),
    ]) {
      final http = _FakeHttpPoster(results: [error]);

      await _action(http, maxAttempts: 3).run(_context());

      expect(http.calls, 3, reason: '$error 应重试到上限');
    }
  });

  test('非 2xx 状态码视为失败并重试', () async {
    final http = _FakeHttpPoster(
      results: const [HttpResponse(statusCode: 500, body: 'oops')],
    );

    await _action(http, maxAttempts: 2).run(_context());

    expect(http.calls, 2);
  });

  test('前几次失败、后续成功时停止重试', () async {
    final http = _FakeHttpPoster(
      results: const [
        HttpResponse(statusCode: 502, body: ''),
        HttpResponse(statusCode: 200, body: '{"code":0}'),
      ],
    );

    await _action(http, maxAttempts: 3).run(_context());

    expect(http.calls, 2, reason: '成功后不该继续重试');
  });

  test('HTTP 200 但业务码非零视为失败并重试', () async {
    // 飞书对 token 失效之类的错误返回 200 + 非零 code，只看状态码会误判成功
    final http = _FakeHttpPoster(
      results: const [
        HttpResponse(
          statusCode: 200,
          body: '{"code":9499,"msg":"bad request"}',
        ),
      ],
    );

    await _action(http, maxAttempts: 2).run(_context());

    expect(http.calls, 2);
  });

  test('响应不是 JSON 时不误报失败', () async {
    final http = _FakeHttpPoster(
      results: const [HttpResponse(statusCode: 200, body: 'ok')],
    );

    await _action(http, maxAttempts: 3).run(_context());

    expect(http.calls, 1);
  });

  test('webhook 未配置时直接跳过，不发请求', () async {
    final http = _FakeHttpPoster();

    await _action(http, url: '  ').run(_context());

    expect(http.calls, 0);
  });

  test('子类覆写 buildMessage 的结果就是发出去的正文', () async {
    final http = _FakeHttpPoster();
    final context = _context()..put(ContextKeys.buildNumber, 12042);

    await _TemplateNotifyAction(
      webhookUrl: 'https://open.feishu.cn/hook',
      httpPoster: http,
    ).run(context);

    expect(http.lastBody, {
      'msg_type': 'text',
      'content': {'text': 'TestApp #12042'},
    });
  });

  test('payloadBuilder can send a non-text Feishu payload', () async {
    final http = _FakeHttpPoster();
    final payload = {
      'msg_type': 'interactive',
      'card': {'schema': '2.0'},
    };

    await FeishuNotifyAction(
      webhookUrl: 'https://open.feishu.cn/hook',
      payloadBuilder: (_) => payload,
      httpPoster: http,
    ).run(_context());

    expect(http.lastBody, payload);
  });

  test('throwOnFailure enforces HTTP 200 and a valid success code', () async {
    for (final response in const [
      HttpResponse(statusCode: 204, body: '{"code":0}'),
      HttpResponse(statusCode: 200, body: 'ok'),
      HttpResponse(statusCode: 200, body: '{"StatusCode":19021}'),
    ]) {
      final http = _FakeHttpPoster(results: [response]);

      await expectLater(
        FeishuNotifyAction(
          webhookUrl: 'https://open.feishu.cn/hook',
          maxAttempts: 1,
          throwOnFailure: true,
          httpPoster: http,
        ).run(_context()),
        throwsA(isA<DeployException>()),
      );
      expect(http.calls, 1);
    }

    final http = _FakeHttpPoster(
      results: const [HttpResponse(statusCode: 200, body: '{"StatusCode":0}')],
    );
    await FeishuNotifyAction(
      webhookUrl: 'https://open.feishu.cn/hook',
      maxAttempts: 1,
      throwOnFailure: true,
      httpPoster: http,
    ).run(_context());
    expect(http.calls, 1);
  });

  test('maxAttempts / retryDelay 在子类上同样生效', () async {
    // 使用者的通知 Action 都是子类，这两个参数够不着就等于只能吃默认值
    final http = _FakeHttpPoster(
      results: const [HttpResponse(statusCode: 500, body: 'oops')],
    );
    final context = _context()..put(ContextKeys.buildNumber, 12042);

    await _TemplateNotifyAction(
      webhookUrl: 'https://open.feishu.cn/hook',
      maxAttempts: 2,
      retryDelay: Duration.zero,
      httpPoster: http,
    ).run(context);

    expect(http.calls, 2, reason: 'maxAttempts 没生效说明没透传');
  });
}
