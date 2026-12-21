import 'package:http/http.dart' as h;
import 'package:yt_audio/yt_audio.dart';

Future<void> main() async {
  final c = h.Client();
  final rt = ProcessJsRuntime.node();
  final cfg = YtAudioConfig.bundled;
  final solver = EjsSolver(
      runtime: rt, httpClient: c, store: MemoryStore(), modules: cfg.ejs);
  final p = cfg.clients['tv_samsung']!;
  final player = await solver.player(p);
  print('player ${player.key} sts ${player.signatureTimestamp}');
  final pr = await PlayerApi(c)
      .fetch('dQw4w9WgXcQ', p, signatureTimestamp: player.signatureTimestamp);
  final f = pr.audioFormats.firstWhere((f) => f.itag == 140);
  final base = Uri.parse(f.baseUrl!);
  final n = base.queryParameters['n'];
  final s = f.signatureCipher!['s']!;
  final solved = await solver.solve(player, n: [n!], sig: [s]);
  print('n $n -> ${solved[n]}');
  print('s $s -> ${solved[s]}');
  print('sp ${f.signatureCipher!['sp']}');
  print('raw cipher url: ${f.signatureCipher!['url']}');
  final params = Map.of(base.queryParameters)
    ..['n'] = solved[n]!
    ..[f.signatureCipher!['sp']!] = solved[s]!;
  print('built: ${base.replace(queryParameters: params)}');
  await rt.dispose();
  c.close();
}
