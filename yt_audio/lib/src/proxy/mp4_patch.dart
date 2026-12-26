import 'dart:typed_data';

/// Byte range `[start, end)` inside the file.
typedef ByteSpan = ({int start, int end});

/// Locates the `moov/trak/mdia/mdhd` duration field of a fragmented MP4.
///
/// YouTube's DASH m4a states the length both in `mdhd` and in the fragments;
/// AVFoundation adds the two, reporting twice the real duration (seeking into
/// the phantom half restarts playback). Fragmented files normally leave
/// `mdhd` at zero, so zeroing that field fixes it without changing the size.
///
/// Returns null when [head] is not a fragmented MP4 or does not contain the
/// whole `moov` box.
ByteSpan? locateFragmentedMdhdDuration(Uint8List head) {
  final data = ByteData.sublistView(head);

  ({int body, int end})? find(int start, int end, String type) {
    var o = start;
    while (o + 8 <= end) {
      var size = data.getUint32(o);
      var hdr = 8;
      if (size == 1) {
        if (o + 16 > end) return null;
        size = data.getUint64(o + 8);
        hdr = 16;
      }
      if (size < hdr || o + size > end) return null;
      if (String.fromCharCodes(head, o + 4, o + 8) == type) {
        return (body: o + hdr, end: o + size);
      }
      o += size;
    }
    return null;
  }

  final moov = find(0, head.length, 'moov');
  if (moov == null || find(moov.body, moov.end, 'mvex') == null) return null;
  final trak = find(moov.body, moov.end, 'trak');
  final mdia = trak == null ? null : find(trak.body, trak.end, 'mdia');
  final mdhd = mdia == null ? null : find(mdia.body, mdia.end, 'mdhd');
  if (mdhd == null) return null;
  final v1 = head[mdhd.body] == 1;
  final start = mdhd.body + (v1 ? 24 : 16);
  final end = start + (v1 ? 8 : 4);
  return end <= mdhd.end ? (start: start, end: end) : null;
}

/// Returns [chunk] (at absolute file offset [pos]) with the bytes inside
/// [span] zeroed. Copies only when they overlap.
List<int> zeroSpan(List<int> chunk, int pos, ByteSpan span) {
  final from = span.start - pos, to = span.end - pos;
  if (to <= 0 || from >= chunk.length) return chunk;
  final out = Uint8List.fromList(chunk);
  out.fillRange(from < 0 ? 0 : from, to > out.length ? out.length : to, 0);
  return out;
}
