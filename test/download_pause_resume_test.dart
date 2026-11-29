import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:app_updater/app_updater.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Serves one file and records the `Range` headers it sees.
class _SlowServer {
  _SlowServer(this.payload);

  final List<int> payload;
  final List<String?> ranges = <String?>[];
  HttpServer? _server;
  HttpClient? _client;

  Uri get url => Uri.parse('http://127.0.0.1:${_server!.port}/app.apk');

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    unawaited(() async {
      await for (final request in _server!) {
        try {
          ranges.add(request.headers.value('range'));
          if (request.method == 'HEAD') {
            request.response.headers.contentLength = payload.length;
            await request.response.close();
            continue;
          }
          final start = _rangeStart(request.headers.value('range'));
          final body = payload.sublist(start);
          request.response.statusCode = start > 0 ? 206 : 200;
          request.response.headers.contentLength = body.length;
          if (start > 0) {
            request.response.headers.set(
              'content-range',
              'bytes $start-${payload.length - 1}/${payload.length}',
            );
          }
          request.response.headers.contentType = ContentType.binary;
          for (var offset = 0; offset < body.length; offset += 1024) {
            final end = (offset + 1024).clamp(0, body.length);
            request.response.add(body.sublist(offset, end));
            await request.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          await request.response.close();
        } catch (_) {
          // The client hung up (pause): keep serving the next request.
        }
      }
    }());
  }

  static int _rangeStart(String? header) {
    if (header == null || !header.startsWith('bytes=')) return 0;
    final value = header.substring('bytes='.length).split('-').first;
    return int.tryParse(value) ?? 0;
  }

  Future<void> stop() async {
    _client?.close(force: true);
    await _server?.close(force: true);
  }
}

class _HttpSource extends UpdateSource {
  _HttpSource(this.candidate);

  final UpdateCandidate candidate;

  @override
  String get id => 'http';

  @override
  Future<UpdateCandidate?> fetchLatest({
    required UpdatePlatform platform,
    String? channel,
    String? abi,
  }) async =>
      candidate;
}

class _SilentNotifier implements UpdateNotifier {
  final List<UpdatePhase> phases = <UpdatePhase>[];

  @override
  Future<void> showUpdateAvailable(UpdateState state) async =>
      phases.add(state.phase);

  @override
  Future<void> showDownloadProgress(UpdateState state) async {}

  @override
  Future<void> showPaused(UpdateState state) async => phases.add(state.phase);

  @override
  Future<void> showReadyToInstall(UpdateState state) async =>
      phases.add(state.phase);

  @override
  Future<void> cancel() async {}

  @override
  Future<void> showError(UpdateState state) async => phases.add(state.phase);
}

class _PausingSource extends UpdateSource {
  _PausingSource(this.candidate, {this.pauseAt = 0.3});

  final UpdateCandidate candidate;
  final double pauseAt;

  @override
  String get id => 'pausing';

  @override
  Future<UpdateCandidate?> fetchLatest({
    required UpdatePlatform platform,
    String? channel,
    String? abi,
  }) async =>
      candidate;

  @override
  Future<PreparedUpdate> prepareDownload(
    UpdateCandidate candidate,
    UpdateArtifact artifact, {
    required Directory workDir,
    Map<String, String>? headers,
    DownloadProgressCallback? onProgress,
    DownloadToken? token,
  }) async {
    final file = File('${workDir.path}/${artifact.fileName}');
    await file.writeAsString('partial');
    onProgress?.call(30, 100);
    if (token != null) {
      token.pause();
      if (token.isPaused) throw const DownloadPausedException();
    }
    onProgress?.call(100, 100);
    return PreparedUpdate(file: file, version: candidate.version);
  }
}

class _CancellingSource extends UpdateSource {
  _CancellingSource(this.candidate);

  final UpdateCandidate candidate;

  @override
  String get id => 'cancelling';

  @override
  Future<UpdateCandidate?> fetchLatest({
    required UpdatePlatform platform,
    String? channel,
    String? abi,
  }) async =>
      candidate;

  @override
  Future<PreparedUpdate> prepareDownload(
    UpdateCandidate candidate,
    UpdateArtifact artifact, {
    required Directory workDir,
    Map<String, String>? headers,
    DownloadProgressCallback? onProgress,
    DownloadToken? token,
  }) async {
    onProgress?.call(30, 100);
    token?.cancel();
    if (token?.isCancelled ?? false) throw const DownloadCancelledException();
    return PreparedUpdate(
      file: File('${workDir.path}/${artifact.fileName}'),
      version: candidate.version,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workDir;
  late _SlowServer server;
  late List<int> payload;

  final candidateFor = (Uri url, List<int> bytes) => UpdateCandidate(
        version: '2.0.0',
        platform: UpdatePlatform.android,
        artifacts: [
          UpdateArtifact(
            fileName: 'app.apk',
            url: url.toString(),
            sizeBytes: bytes.length,
            sha256: sha256.convert(bytes).toString(),
          ),
        ],
      );

  AppUpdateController build(UpdateSource source, UpdateNotifier notifier) =>
      AppUpdateController(
        source: source,
        notifier: notifier,
        workDir: workDir,
        options: const AutoUpdateOptions(),
        currentVersionProvider: () async => '1.0.0',
      );

  setUp(() async {
    // The test binding fakes every HttpClient; talk to the loopback server.
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    workDir = await Directory.systemTemp.createTemp('app_updater_pause');
    payload = List<int>.generate(32 * 1024, (i) => i % 251);
    server = _SlowServer(payload);
    await server.start();
  });

  tearDown(() async {
    await server.stop();
    if (workDir.existsSync()) await workDir.delete(recursive: true);
  });

  test('a partial file is resumed with a Range request', () async {
    final controller = build(
      _HttpSource(candidateFor(server.url, payload)),
      _SilentNotifier(),
    );
    await controller.check();

    const offset = 4096;
    await File('${workDir.path}/app.apk.part')
        .writeAsBytes(payload.sublist(0, offset));

    final state = await controller.download();

    expect(state.phase, UpdatePhase.readyToInstall, reason: '${state.error}');
    expect(await File('${workDir.path}/app.apk').readAsBytes(), payload);
    expect(server.ranges, contains('bytes=$offset-'));
  });

  test('a stale partial is refetched from zero when the checksum fails',
      () async {
    final controller = build(
      _HttpSource(candidateFor(server.url, payload)),
      _SilentNotifier(),
    );
    await controller.check();

    const offset = 4096;
    await File('${workDir.path}/app.apk.part')
        .writeAsBytes(List<int>.filled(offset, 7));

    final state = await controller.download();

    expect(state.phase, UpdatePhase.readyToInstall, reason: '${state.error}');
    expect(await File('${workDir.path}/app.apk').readAsBytes(), payload);
  });

  test('pause stops the transfer and keeps it resumable', () async {
    final notifier = _SilentNotifier();
    final controller =
        build(_PausingSource(candidateFor(server.url, payload)), notifier);
    await controller.check();

    final state = await controller.download();

    expect(state.phase, UpdatePhase.paused);
    expect(state.updateAvailable, isTrue);
    expect(notifier.phases, contains(UpdatePhase.paused));
    expect(state.prepared, isNull);
  });

  test('cancel drops the partial and goes back to available', () async {
    final controller = build(
        _CancellingSource(candidateFor(server.url, payload)),
        _SilentNotifier());
    await controller.check();

    final state = await controller.download();

    expect(state.phase, UpdatePhase.available);
    expect(state.progress, 0);
    expect(state.prepared, isNull);
    expect(File('${workDir.path}/app.apk.part').existsSync(), isFalse);
  });

  test('cancel while paused forgets the download', () async {
    final controller = build(
        _PausingSource(candidateFor(server.url, payload)), _SilentNotifier());
    await controller.check();
    await controller.download();

    controller.cancelDownload();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(controller.state.phase, UpdatePhase.available);
  });
}
