import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 一次 HTTP 响应。
class FetchResponse {
  const FetchResponse({
    required this.statusCode,
    required this.headers,
    required this.bytes,
    required this.finalUrl,
    this.cookies = const {},
  });

  final int statusCode;

  /// 小写的响应头。
  final Map<String, String> headers;
  final List<int> bytes;

  /// 服务器这次发下来的 cookie（名字 → 值）。
  final Map<String, String> cookies;

  /// 跟随重定向后的最终地址。
  final String finalUrl;

  String get text => const Utf8Decoder(allowMalformed: true).convert(bytes);
  Object? get json => jsonDecode(text);

  /// requests 的 `raise_for_status`。
  void ensureOk() {
    if (statusCode >= 400) throw HttpException('HTTP $statusCode', uri: Uri.tryParse(finalUrl));
  }
}

/// 下载到文件的结果。
class DownloadResponse {
  const DownloadResponse({required this.contentType, required this.finalUrl});

  /// 去掉参数、小写的 Content-Type，例如 `video/mp4`。
  final String contentType;
  final String finalUrl;
}

/// 基于 dart:io 的 HTTP 客户端，对应 4.0 里 requests 的用法：自动跟随重定向、可取最终地址、流式下载。
class HttpFetcher {
  HttpFetcher({
    HttpClient Function()? clientFactory,
    this.timeout = const Duration(seconds: 15),
    this.rewrite,
    this.restore,
  }) : _clientFactory = clientFactory ?? HttpClient.new;

  final HttpClient Function() _clientFactory;
  final Duration timeout;

  /// 测试用：把请求改发到本地服务器。
  final Uri Function(Uri uri)? rewrite;

  /// 测试用：把本地服务器地址还原成原始地址（作为“最终地址”返回给调用方）。
  final Uri Function(Uri uri)? restore;

  Uri _target(String url) {
    final uri = Uri.parse(url);
    return rewrite?.call(uri) ?? uri;
  }

  Future<FetchResponse> get(String url, {Map<String, String>? headers, Map<String, Object?>? query}) =>
      _send('GET', _withQuery(url, query), headers: headers);

  /// `application/x-www-form-urlencoded` 表单（requests 的 `data=dict`）。
  Future<FetchResponse> postForm(String url, Map<String, Object?> form, {Map<String, String>? headers}) {
    final body = form.entries
        .map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent('${e.value ?? ''}')}')
        .join('&');
    return _send(
      'POST',
      url,
      headers: {'Content-Type': 'application/x-www-form-urlencoded', ...?headers},
      body: utf8.encode(body),
    );
  }

  /// 原样字符串正文（需要自己带 Content-Type）。
  Future<FetchResponse> postRaw(String url, String body, {Map<String, String>? headers}) =>
      _send('POST', url, headers: headers, body: utf8.encode(body));

  /// [onAbortable] 拿到一个“立即断开”的函数（取消时调用，请求马上以异常结束）。
  Future<FetchResponse> postJson(
    String url,
    Object? json, {
    Map<String, String>? headers,
    void Function(void Function() abort)? onAbortable,
  }) => _send(
    'POST',
    url,
    headers: {'Content-Type': 'application/json', ...?headers},
    body: utf8.encode(jsonEncode(json)),
    onAbortable: onAbortable,
  );

  Future<FetchResponse> put(String url, List<int> bytes, {Map<String, String>? headers}) =>
      _send('PUT', url, headers: headers, body: bytes);

  /// 跟随重定向，只取最终地址，不下载正文（4.0 的 `follow_redirect`）；出错时返回原地址。
  Future<String> finalUrl(String url, {Map<String, String>? headers}) async {
    final client = _clientFactory();
    try {
      final request = await client.getUrl(_target(url)).timeout(timeout);
      headers?.forEach(request.headers.set);
      request.followRedirects = true;
      request.maxRedirects = 10;
      final response = await request.close().timeout(timeout);
      return _resolveFinal(_target(url).toString(), response.redirects);
    } catch (_) {
      return url;
    } finally {
      client.close(force: true);
    }
  }

  /// 流式下载到 [target]，返回 Content-Type 和最终地址；HTTP 错误时抛出。
  /// [onProgress] 报已经收到多少字节、一共多少（服务器没说时为 -1）。
  Future<DownloadResponse> download(
    String url,
    File target, {
    Map<String, String>? headers,
    void Function(int received, int total)? onProgress,
  }) async {
    final client = _clientFactory();
    try {
      final request = await client.getUrl(_target(url)).timeout(timeout);
      headers?.forEach(request.headers.set);
      final response = await request.close().timeout(timeout);
      if (response.statusCode >= 400) {
        throw HttpException('HTTP ${response.statusCode}', uri: Uri.tryParse(url));
      }
      final type = (response.headers.contentType?.mimeType ?? '').toLowerCase();
      // 服务器返回的是网页、接口报错（登录页、链接过期）时不当成视频保存。
      if (type.startsWith('text/') || type == 'application/json' || type == 'application/xml') {
        throw HttpException('服务器返回的不是媒体文件（$type），链接可能已过期', uri: Uri.tryParse(url));
      }
      final sink = target.openWrite();
      try {
        // 连着 [timeout] 收不到新数据就放弃（以前服务器发了一点就不动了，会一直卡在“下载中”）。
        var received = 0;
        final total = response.contentLength;
        await response
            .timeout(timeout)
            .map((chunk) {
              received += chunk.length;
              onProgress?.call(received, total);
              return chunk;
            })
            .pipe(sink);
      } finally {
        await sink.close();
      }
      if (await target.length() == 0) throw HttpException('下载到的文件是空的', uri: Uri.tryParse(url));
      return DownloadResponse(contentType: type, finalUrl: _resolveFinal(_target(url).toString(), response.redirects));
    } finally {
      client.close(force: true);
    }
  }

  Future<FetchResponse> _send(
    String method,
    String url, {
    Map<String, String>? headers,
    List<int>? body,
    void Function(void Function() abort)? onAbortable,
  }) async {
    final client = _clientFactory();
    onAbortable?.call(() => client.close(force: true));
    try {
      final request = await client.openUrl(method, _target(url)).timeout(timeout);
      headers?.forEach(request.headers.set);
      if (body != null) {
        request.contentLength = body.length;
        request.add(body);
      }
      final response = await request.close().timeout(timeout);
      final bytes = await response.fold<List<int>>(<int>[], (all, chunk) => all..addAll(chunk)).timeout(timeout * 4);
      final map = <String, String>{};
      response.headers.forEach((name, values) => map[name.toLowerCase()] = values.join(','));
      return FetchResponse(
        statusCode: response.statusCode,
        headers: map,
        bytes: bytes,
        cookies: {for (final c in response.cookies) c.name: c.value},
        finalUrl: _resolveFinal(_target(url).toString(), response.redirects),
      );
    } finally {
      client.close(force: true);
    }
  }

  String _resolveFinal(String url, List<RedirectInfo> redirects) {
    var current = Uri.parse(url);
    for (final r in redirects) {
      current = current.resolveUri(r.location);
    }
    return (restore?.call(current) ?? current).toString();
  }

  static String _withQuery(String url, Map<String, Object?>? query) {
    if (query == null || query.isEmpty) return url;
    final uri = Uri.parse(url);
    return uri
        .replace(queryParameters: {...uri.queryParameters, for (final e in query.entries) e.key: '${e.value}'})
        .toString();
  }
}
