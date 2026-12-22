/// YouTube Music search/browse client built on `yt_innertube`.
library;

export 'package:yt_innertube/yt_innertube.dart'
    show InnertubeClient, InnertubeException, ClientProfile;

export 'models/models.dart';
export 'src/mixins/browsing.dart' show playlistIdTrimmer;
export 'src/mixins/search.dart' show getSearchParams;
export 'src/yt_music_service.dart';
export 'src/yt_search_client.dart';
