import 'dart:async';
import 'dart:convert';

import '../utils/exceptions.dart';
import '../pipeline_context.dart';
import '../utils/http_poster.dart';
import '../utils/http_poster_impl.dart';
import 'pipeline_action.dart';

/// Builds a JSON payload for a Feishu (Lark) webhook.
typedef FeishuPayloadBuilder = FutureOr<Object> Function(
  PipelineContext context,
);

/// Sends a message to a Feishu (Lark) webhook.
///
/// Subclasses that need to compose the text from the pipeline context override
/// [buildMessage] instead of passing a fixed [message] — that is how you build
/// a "new build" notification: the wording, ordering, and which context keys to
/// show are yours to decide, while sending / retrying / error handling stay
/// here. For non-text payloads, provide [payloadBuilder].
///
/// By default, notification failures are logged and do not fail the pipeline.
/// Set [throwOnFailure] when a successful notification is required for the
/// pipeline to succeed.
class FeishuNotifyAction extends PipelineAction {
  /// Creates a Feishu notification action.
  ///
  /// [webhookUrl] is the Feishu bot webhook URL. Empty means "skip silently".
  /// [message] is the plain-text message body to send; subclasses that build
  /// the text from the context leave it empty and override [buildMessage].
  /// [payloadBuilder] can provide an arbitrary JSON payload, for example an
  /// interactive card. When set, it takes precedence over [message].
  /// [maxAttempts] is how many times to try before giving up (default: 3).
  /// [retryDelay] is the pause between attempts (default: 3s).
  /// [throwOnFailure] makes the pipeline fail after all attempts fail (default:
  /// false). When enabled, success requires HTTP 200 and a valid zero-valued
  /// `code` or `StatusCode` in the response.
  ///
  /// 最坏耗时 ≈ `maxAttempts × 15s + (maxAttempts - 1) × retryDelay`
  /// （默认约 51 秒）。飞书长时间不可用时不想让流水线干等这么久，就调小
  /// [maxAttempts]。
  /// [httpPoster] overrides the default [HttpPoster] for testing.
  FeishuNotifyAction({
    required this.webhookUrl,
    this.message = '',
    this.payloadBuilder,
    this.maxAttempts = 3,
    this.retryDelay = const Duration(seconds: 3),
    this.throwOnFailure = false,
    HttpPoster? httpPoster,
  }) : _http = httpPoster ?? HttpPosterImpl();

  /// Feishu bot webhook URL.
  final String webhookUrl;

  /// Plain-text message body to send. Empty when [buildMessage] is overridden.
  final String message;

  /// Optional builder for an arbitrary Feishu JSON payload.
  final FeishuPayloadBuilder? payloadBuilder;

  /// Maximum number of attempts before giving up.
  final int maxAttempts;

  /// Pause between attempts.
  final Duration retryDelay;

  /// Whether to throw [DeployException] after all attempts fail.
  final bool throwOnFailure;

  final HttpPoster _http;

  /// open.feishu.cn 有十几个 GSLB 节点，挑中不健康的会一直干等到系统默认超时。
  /// 这里快速失败，换节点交给外层重试。
  static const _connectTimeout = Duration(seconds: 5);
  static const _requestTimeout = Duration(seconds: 15);

  @override
  String get name => 'Send Feishu Notification';

  /// Builds the text to send. Defaults to the fixed [message].
  ///
  /// Override in a subclass to compose the body from [context] — the retry and
  /// error handling in [run] then apply unchanged.
  Future<String> buildMessage(PipelineContext context) async => message;

  /// Builds the JSON payload to send. Defaults to a plain-text message.
  Future<Object> buildPayload(PipelineContext context) async {
    final builder = payloadBuilder;
    if (builder != null) return await builder(context);
    return {
      'msg_type': 'text',
      'content': {'text': await buildMessage(context)},
    };
  }

  @override
  Future<void> run(PipelineContext context) async {
    final log = context.logger;

    if (webhookUrl.trim().isEmpty) {
      log.info('Feishu webhook not configured — skipping notification.');
      return;
    }

    final payload = await buildPayload(context);

    log.info('Sending Feishu notification...');
    String? lastFailure;

    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      if (attempt > 1) {
        log.info('Retrying Feishu notification ($attempt/$maxAttempts)...');
        await Future.delayed(retryDelay);
      }

      String? failure;
      try {
        final response = await _http.postJson(
          Uri.parse(webhookUrl.trim()),
          payload,
          connectTimeout: _connectTimeout,
          timeout: _requestTimeout,
        );
        failure = _failureReason(response, strict: throwOnFailure);
      } catch (e) {
        failure = e.toString();
      }

      if (failure == null) {
        log.success('Feishu notification sent.');
        return;
      }
      log.error(
        'Feishu notification attempt $attempt/$maxAttempts failed: $failure',
      );
      lastFailure = failure;
    }

    log.error(
      'Feishu notification failed after $maxAttempts attempts.'
      '${throwOnFailure ? '' : ' Build result is unaffected.'}',
    );
    if (throwOnFailure) {
      throw DeployException(
        lastFailure ?? 'Feishu notification failed after $maxAttempts attempts',
      );
    }
  }

  /// 返回失败原因；真正成功时返回 `null`。
  ///
  /// 只看状态码不够：飞书对业务错误（token 失效、机器人被移除、限流）返回的是
  /// **HTTP 200** 加一个非零的 `code`。
  String? _failureReason(HttpResponse response, {required bool strict}) {
    final body = response.body.trim();
    if (strict ? response.statusCode != 200 : !response.isSuccess) {
      if (strict) return 'HTTP ${response.statusCode}';
      return body.isEmpty
          ? 'HTTP ${response.statusCode}'
          : 'HTTP ${response.statusCode}: $body';
    }
    if (body.isEmpty) return strict ? 'empty response body' : null;

    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } catch (_) {
      return strict ? 'invalid JSON response' : null;
    }
    if (decoded is! Map) return strict ? 'invalid JSON response' : null;

    if (!strict) {
      final code = decoded['code'];
      if (code is int && code != 0) {
        return 'webhook rejected the message '
            '(code=$code, msg=${decoded['msg']})';
      }
      return null;
    }

    var sawStatus = false;
    int? errorCode;
    for (final key in const ['code', 'StatusCode']) {
      if (!decoded.containsKey(key)) continue;
      final code = decoded[key];
      if (code is! int) return 'invalid webhook response status';
      sawStatus = true;
      if (code != 0) errorCode ??= code;
    }
    if (!sawStatus) return 'webhook response is missing a status code';
    if (errorCode != null) {
      return 'webhook rejected the message (code=$errorCode)';
    }
    return null;
  }
}
