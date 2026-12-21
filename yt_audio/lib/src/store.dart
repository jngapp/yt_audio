import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// Minimal persistent string store used for caching config, solver scripts,
/// preprocessed player JS and resolved URLs.
abstract class KeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Volatile in-memory store (default when no persistent store is given).
class MemoryStore implements KeyValueStore {
  final _data = <String, String>{};

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String value) async => _data[key] = value;

  @override
  Future<void> delete(String key) async => _data.remove(key);
}

/// File-backed store: one file per key inside [directory].
class DirectoryStore implements KeyValueStore {
  final Directory directory;

  DirectoryStore(this.directory);

  File _file(String key) => File(
      '${directory.path}${Platform.pathSeparator}${sha1.convert(utf8.encode(key))}');

  @override
  Future<String?> read(String key) async {
    final file = _file(key);
    try {
      return await file.readAsString();
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<void> write(String key, String value) async {
    await directory.create(recursive: true);
    final file = _file(key);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(value, flush: true);
    await tmp.rename(file.path);
  }

  @override
  Future<void> delete(String key) async {
    final file = _file(key);
    if (await file.exists()) await file.delete();
  }
}
