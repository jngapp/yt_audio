/// Describes one InnerTube client (mirrors an entry of yt-dlp's INNERTUBE_CLIENTS).
///
/// Profiles are data, not code: they ship in the bundled defaults and can be
/// replaced at runtime by the remote config so YouTube-side changes do not
/// require an app release.
class ClientProfile {
  static const defaultUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  /// yt-dlp style id, e.g. `visionos`, `tv_samsung`.
  final String id;

  /// The `context.client` object sent to `/youtubei/v1/player`.
  final Map<String, dynamic> client;

  /// Numeric client name sent as `X-Youtube-Client-Name`.
  final int clientNameId;

  /// InnerTube host (`www.youtube.com` or `music.youtube.com`).
  final String host;

  /// Whether stream URLs need n/sig challenges solved with the player JS.
  final bool requiresJsPlayer;

  /// Player JS path below `/s/player/<id>/` used for this client.
  final String? playerJsPath;

  /// Whether googlevideo (GVS) requests require a PO token for https formats.
  final bool requiresPoToken;

  /// Additional top-level request body fields (e.g. `thirdParty`).
  final Map<String, dynamic> extraBody;

  const ClientProfile({
    required this.id,
    required this.client,
    required this.clientNameId,
    this.host = 'www.youtube.com',
    this.requiresJsPlayer = true,
    this.playerJsPath,
    this.requiresPoToken = false,
    this.extraBody = const {},
  });

  String get clientName => client['clientName'] as String;

  String get clientVersion => client['clientVersion'] as String;

  String get userAgent => (client['userAgent'] as String?) ?? defaultUserAgent;

  factory ClientProfile.fromJson(Map<String, dynamic> json) => ClientProfile(
        id: json['id'] as String,
        client: Map<String, dynamic>.from(json['client'] as Map),
        clientNameId: json['clientNameId'] as int,
        host: json['host'] as String? ?? 'www.youtube.com',
        requiresJsPlayer: json['requiresJsPlayer'] as bool? ?? true,
        playerJsPath: json['playerJsPath'] as String?,
        requiresPoToken: json['requiresPoToken'] as bool? ?? false,
        extraBody: Map<String, dynamic>.from(json['extraBody'] as Map? ?? {}),
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'client': client,
        'clientNameId': clientNameId,
        'host': host,
        'requiresJsPlayer': requiresJsPlayer,
        if (playerJsPath != null) 'playerJsPath': playerJsPath,
        'requiresPoToken': requiresPoToken,
        if (extraBody.isNotEmpty) 'extraBody': extraBody,
      };

  @override
  String toString() => 'ClientProfile($id)';
}
