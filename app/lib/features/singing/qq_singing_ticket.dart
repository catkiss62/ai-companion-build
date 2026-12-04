import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'singing_request.dart';
import 'song_title_match.dart';

String qqSongDigest(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

class QqSingingTicket {
  const QqSingingTicket(this._data);
  final Map<String, dynamic> _data;
  Map<String, dynamic> get data => Map.unmodifiable(_data);
  String get renderRequest => _data['renderRequest'] as String? ?? approvalId;
  String get model => _s('model');
  bool get dispatched => _data['dispatched'] == true;
  String _s(String k) => _data[k] as String? ?? '';
  String get id => _s('id');
  String get scope => _s('scope');
  String get group => _s('group');
  String get groupName => _s('groupName');
  String get requester => _s('requester');
  String get requesterName => _s('requesterName');
  String get conversationId => _s('conversationId');
  String get messageId => _s('messageId');
  String get state => _s('state');
  String get jobId => _s('jobId');
  String get attempt => _s('attempt');
  String get token => _s('token');
  String get receipt => _s('receipt');
  String get signature => _s('signature');
  String get restore => _s('restore');
  String get device => _s('device');
  String get approvalId => 'qq-song-approval-$id';
  int get receivedAt => _data['receivedAt'] as int;
  int get claimedAt => _data['claimedAt'] as int? ?? 0;
  bool get notified => _data['notified'] == true;
  Map<String, String> get authority =>
      Map<String, String>.from(_data['authority'] as Map? ?? {});
  SingingRequest get request {
    final r = _data['request'] as Map;
    return SingingRequest(
      r['title'],
      artist: r['artist'],
      sourceLink: r['link'],
      aCappella: r['dry'],
      forceNew: r['new'],
      replayOnly: r['replay'],
      styleSpecified: r['styleSpecified'],
      segmentMode: r['segment'],
      segmentStartMs: r['from'],
      segmentEndMs: r['to'],
      pitchMode: r['pitch'],
      segmentSpecified: r['segmentSpecified'],
      pitchSpecified: r['pitchSpecified'],
    );
  }

  String get title => request.title.isEmpty ? '分享链接里的歌' : request.title;
  String get description {
    final r = request;
    return [
      '《$title》',
      if (r.artist.isNotEmpty) r.artist,
      if (r.aCappella) '清唱',
      if (r.segmentMode == 'chorus') '副歌',
      if (r.segmentMode == 'custom')
        '${formatSingingTime(r.segmentStartMs)}–${formatSingingTime(r.segmentEndMs)}',
      if (r.pitchMode == 'octave') '人声升八度',
    ].join(' · ');
  }

  String get who => requesterName.isEmpty ? '有位群友' : requesterName;
  String get where => groupName.isEmpty ? 'QQ群' : groupName;
  String get reason => _s('reason');
  String encode() => jsonEncode(_data);
  QqSingingTicket withFields(Map<String, dynamic> update) =>
      QqSingingTicket({..._data, ...update});
  static Map<String, dynamic> encodeRequest(SingingRequest r) => {
    'title': r.title,
    'artist': r.artist,
    'link': r.sourceLink,
    'dry': r.aCappella,
    'new': r.forceNew,
    'replay': r.replayOnly,
    'styleSpecified': r.styleSpecified,
    'segment': r.segmentMode,
    'from': r.segmentStartMs,
    'to': r.segmentEndMs,
    'pitch': r.pitchMode,
    'segmentSpecified': r.segmentSpecified,
    'pitchSpecified': r.pitchSpecified,
  };
  static String signatureFor(SingingRequest r) => qqSongDigest([
    SongTitleMatch.normalize(r.title),
    SongTitleMatch.normalize(r.artist),
    r.sourceLink,
    r.aCappella,
    r.segmentMode,
    r.segmentStartMs,
    r.segmentEndMs,
    r.pitchMode,
    r.forceNew,
    if (r.replayOnly)
      [r.replayOnly, r.styleSpecified, r.segmentSpecified, r.pitchSpecified],
  ]);
}
