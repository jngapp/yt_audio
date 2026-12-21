// Regenerates the client config from yt-dlp's sources.
//
//   dart run tool/sync_clients.dart [--ref master]
//
// Writes:
//   config/yt_audio_config.json                          (remote config, e.g. GitHub raw)
//   server/yt_audio_server/config/yt_audio_config.json   (served by /v1/config)
//   lib/src/config/defaults.g.dart                       (bundled defaults)
// Prints "CHANGED" when files were updated, "UNCHANGED" otherwise.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

const _repo = 'yt-dlp/yt-dlp';
const _ejsRepo = 'yt-dlp/ejs';
const _fallbackClients = ['ios_producer', 'web_embedded'];
const _contextKeys = {
  'clientName',
  'clientVersion',
  'userAgent',
  'deviceMake',
  'deviceModel',
  'osName',
  'osVersion',
  'androidSdkVersion',
};

Future<void> main(List<String> args) async {
  final refIndex = args.indexOf('--ref');
  final ref = refIndex >= 0 ? args[refIndex + 1] : 'master';
  final raw = 'https://raw.githubusercontent.com/$_repo/$ref/yt_dlp';

  final base = await _get('$raw/extractor/youtube/_base.py');
  final video = await _get('$raw/extractor/youtube/_video.py');
  final vendorInfo =
      await _get('$raw/extractor/youtube/jsc/_builtin/vendor/_info.py');

  final defaultsBySuffix = _pyStrDict(
      _section(video, '_DEFAULT_PLAYER_JS_VARIANT_BY_STS_SUFFIX = {', '}'));
  final variantPaths = _pyStrDict(
      _section(video, '_PLAYER_JS_VARIANT_MAP_BY_STS_SUFFIX = {', '\n    }'));

  final clients = <Map<String, dynamic>>[];
  final clientsSrc = _section(base, 'INNERTUBE_CLIENTS = {', '\n}\n');
  final starts = RegExp(r"^    '([a-z0-9_]+)': \{$", multiLine: true)
      .allMatches(clientsSrc);
  final startList = starts.toList();
  for (var i = 0; i < startList.length; i++) {
    final id = startList[i].group(1)!;
    final end =
        i + 1 < startList.length ? startList[i + 1].start : clientsSrc.length;
    final block = clientsSrc.substring(startList[i].end, end);
    if (RegExp(r"'REQUIRE_AUTH':\s*True").hasMatch(block)) continue;

    final context = <String, dynamic>{};
    final ctxSrc = _section(block, "'client': {", '}');
    for (final m
        in RegExp(r"'(\w+)':\s*(?:'([^']*)'|(\d+))").allMatches(ctxSrc)) {
      if (!_contextKeys.contains(m.group(1))) continue;
      context[m.group(1)!] = m.group(2) ?? int.parse(m.group(3)!);
    }
    final nameId = RegExp(r"'INNERTUBE_CONTEXT_CLIENT_NAME':\s*(\d+)")
        .firstMatch(block)
        ?.group(1);
    if (nameId == null || !context.containsKey('clientName')) continue;

    final requiresJs = !RegExp(r"'REQUIRE_JS_PLAYER':\s*False").hasMatch(block);
    final stsSuffix =
        RegExp(r"'FORCE_STS_SUFFIX':\s*'(\d+)'").firstMatch(block)?.group(1) ??
            '';
    final requiresPot = block.contains('**WEB_PO_TOKEN_POLICIES') ||
        RegExp(r'StreamingProtocol\.HTTPS:\s*GvsPoTokenPolicy\(\s*required=True')
            .hasMatch(block);
    final host =
        RegExp(r"'INNERTUBE_HOST':\s*'([^']+)'").firstMatch(block)?.group(1);

    clients.add({
      'id': id,
      'client': context,
      'clientNameId': int.parse(nameId),
      if (host != null) 'host': host,
      'requiresJsPlayer': requiresJs,
      if (requiresJs) 'playerJsPath': variantPaths[defaultsBySuffix[stsSuffix]],
      'requiresPoToken': requiresPot,
    });
  }

  final ids = clients.map((c) => c['id']).toSet();
  List<String> tuple(String name) {
    final m = RegExp('$name = \\(([^)]*)\\)').firstMatch(video);
    if (m == null) throw StateError('Could not find $name');
    return RegExp(r"'([a-z0-9_]+)'")
        .allMatches(m.group(1)!)
        .map((e) => e.group(1)!)
        .where(ids.contains)
        .toList();
  }

  final ejsVersion =
      RegExp(r"VERSION = '([^']+)'").firstMatch(vendorInfo)!.group(1)!;
  final sha3Hashes = {
    for (final m
        in RegExp(r"'([\w.]+\.js)': '([0-9a-f]+)'").allMatches(vendorInfo))
      m.group(1)!: m.group(2)!,
  };
  Future<Map<String, String>> pinned(String file) async {
    final url =
        'https://github.com/$_ejsRepo/releases/download/$ejsVersion/$file';
    final res = await http.get(Uri.parse(url));
    if (res.statusCode != 200) {
      throw StateError('GET $url -> ${res.statusCode}');
    }
    final expected = sha3Hashes[file];
    if (expected == null) throw StateError('yt-dlp has no hash for $file');
    final actual = await _sha3_512(res.bodyBytes);
    if (actual == null) {
      stderr.writeln('warning: python not found, skipping SHA3 check of $file');
    } else if (actual != expected) {
      throw StateError('SHA3-512 mismatch for $file (yt-dlp vendor hash)');
    }
    return {'url': url, 'sha256': sha256.convert(res.bodyBytes).toString()};
  }

  final config = {
    'schemaVersion': 1,
    'generatedAt': DateTime.now().toUtc().toIso8601String(),
    'source': 'https://github.com/$_repo/tree/$ref',
    'clients': clients,
    'defaultClients': tuple('_DEFAULT_CLIENTS'),
    'jslessClients': tuple('_DEFAULT_JSLESS_CLIENTS'),
    'fallbackClients': _fallbackClients.where(ids.contains).toList(),
    'ejs': {
      'version': ejsVersion,
      'lib': await pinned('yt.solver.lib.min.js'),
      'core': await pinned('yt.solver.core.min.js'),
    },
  };

  await _verifyReleaseDigests(ejsVersion, config['ejs'] as Map);

  final changed = _writeIfChanged(config);
  stdout.writeln(changed ? 'CHANGED' : 'UNCHANGED');
}

Future<void> _verifyReleaseDigests(String version, Map ejs) async {
  final res = await http.get(Uri.parse(
      'https://api.github.com/repos/$_ejsRepo/releases/tags/$version'));
  if (res.statusCode != 200) {
    stderr.writeln(
        'warning: could not verify release digests (${res.statusCode})');
    return;
  }
  final assets = (json.decode(res.body)['assets'] as List).cast<Map>();
  for (final entry in [ejs['lib'] as Map, ejs['core'] as Map]) {
    final name = (entry['url'] as String).split('/').last;
    final digest = assets.firstWhere((a) => a['name'] == name)['digest'];
    if (digest != null && digest != 'sha256:${entry['sha256']}') {
      throw StateError('Digest mismatch for $name: $digest');
    }
  }
}

bool _writeIfChanged(Map<String, dynamic> config) {
  final jsonFile = File('config/yt_audio_config.json');
  final dartFile = File('lib/src/config/defaults.g.dart');

  String stable(Map<String, dynamic> c) =>
      json.encode({...c}..remove('generatedAt'));
  if (jsonFile.existsSync()) {
    final old =
        json.decode(jsonFile.readAsStringSync()) as Map<String, dynamic>;
    if (stable(old) == stable(config)) return false;
  }

  final pretty = const JsonEncoder.withIndent('  ').convert(config);
  for (final file in [
    jsonFile,
    File('server/yt_audio_server/config/yt_audio_config.json'),
  ]) {
    file
      ..createSync(recursive: true)
      ..writeAsStringSync('$pretty\n');
  }
  final escaped = pretty.replaceAll(r'$', r'\$');
  dartFile.writeAsStringSync('''
// GENERATED by tool/sync_clients.dart from yt-dlp. DO NOT EDIT.
// ignore_for_file: prefer_single_quotes, lines_longer_than_80_chars

const Map<String, dynamic> config = $escaped;
''');
  return true;
}

/// package:crypto has no SHA3, so delegate to Python's hashlib when present.
Future<String?> _sha3_512(List<int> bytes) async {
  final dir = await Directory.systemTemp.createTemp('yta_sha3_');
  try {
    final file = File('${dir.path}${Platform.pathSeparator}blob')
      ..writeAsBytesSync(bytes);
    for (final exe in ['python3', 'python']) {
      try {
        final res = await Process.run(exe, [
          '-c',
          'import hashlib,sys;print(hashlib.sha3_512(open(sys.argv[1],"rb").read()).hexdigest())',
          file.path,
        ]);
        final out = (res.stdout as String).trim();
        if (res.exitCode == 0 && out.length == 128) return out;
      } on ProcessException {
        continue;
      }
    }
    return null;
  } finally {
    await dir.delete(recursive: true);
  }
}

Future<String> _get(String url) async {
  final res = await http.get(Uri.parse(url));
  if (res.statusCode != 200) throw StateError('GET $url -> ${res.statusCode}');
  return res.body;
}

String _section(String src, String start, String end) {
  final s = src.indexOf(start);
  if (s < 0) throw StateError('Section "$start" not found');
  final e = src.indexOf(end, s + start.length);
  return src.substring(s + start.length, e < 0 ? src.length : e);
}

Map<String, String> _pyStrDict(String src) => {
      for (final m in RegExp(r"'([^']*)':\s*'([^']*)'").allMatches(src))
        m.group(1)!: m.group(2)!,
    };
