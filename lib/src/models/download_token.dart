/// Cooperative control of a running download.
///
/// [AppUpdateController.pauseDownload] flips [pause] on the token it handed to
/// the source; the transfer stops at the next chunk, keeps the `.part` file and
/// the next `download()` call resumes from its length with a `Range` request.
class DownloadToken {
  bool _paused = false;
  bool _cancelled = false;

  bool get isPaused => _paused;
  bool get isCancelled => _cancelled;

  void pause() => _paused = true;

  void resume() => _paused = false;

  void cancel() => _cancelled = true;
}

/// Thrown when [DownloadToken.pause] stopped a transfer; the partial file is
/// kept so the next attempt continues where it stopped.
class DownloadPausedException implements Exception {
  const DownloadPausedException();

  @override
  String toString() => 'Download paused';
}

/// Thrown when [DownloadToken.cancel] stopped a transfer; the partial file is
/// deleted.
class DownloadCancelledException implements Exception {
  const DownloadCancelledException();

  @override
  String toString() => 'Download cancelled';
}
