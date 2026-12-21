import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:yt_audio/yt_audio.dart';

/// Persistent [KeyValueStore] in the app support directory. Holds the remote
/// config, solver scripts, preprocessed player JS and resolved URLs.
class FileCacheStore implements KeyValueStore {
  final Future<Directory> Function() _directory;
  Future<DirectoryStore>? _store;

  FileCacheStore({Future<Directory> Function()? directory})
      : _directory = directory ??
            (() async => Directory(
                '${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}yt_audio'));

  Future<DirectoryStore> get _delegate =>
      _store ??= _directory().then(DirectoryStore.new);

  @override
  Future<String?> read(String key) async => (await _delegate).read(key);

  @override
  Future<void> write(String key, String value) async =>
      (await _delegate).write(key, value);

  @override
  Future<void> delete(String key) async => (await _delegate).delete(key);
}
