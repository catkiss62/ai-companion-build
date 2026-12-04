part of 'song_source.dart';

class _SongLookup {
  _SongLookup(this.title, this.artist);
  final String title, artist;
  String get terms => artist.isEmpty ? title : '$title $artist';
  bool exact = false;
  bool restricted = false;
  bool providerMatch = false, incompleteCatalog = false;
  void noteExact() {
    exact = true;
    providerMatch = true;
  }

  bool _matchesArtist(List<String> artists) {
    if (artist.isEmpty) return true;
    final wanted = SongTitleMatch.normalize(artist);
    return artists.any((a) => SongTitleMatch.normalize(a) == wanted) ||
        SongTitleMatch.normalize(artists.join(' / ')) == wanted;
  }

  final _close = <String, SongSourceConfirmation>{};

  bool matches(String name, List<String> artists) {
    if (!_matchesArtist(artists)) return false;
    return SongSource._matches(title, name, artists);
  }

  bool catalogSong(
    String name,
    List<String> artists,
    Uri page,
    bool accessible,
  ) {
    if (name.trim().isEmpty) return false;
    if (matches(name, artists)) {
      noteExact();
      if (!accessible) restricted = true;
      return accessible;
    }
    if (!accessible ||
        exact ||
        SongSource._nonVocal.hasMatch(name) ||
        SongSource._wrongVersion.hasMatch(name) ||
        SongSource._live.hasMatch(name) && !SongSource._live.hasMatch(title) ||
        !_matchesArtist(artists)) {
      return false;
    }
    if (!SongTitleMatch.near(title, name)) return false;
    final performer = artists.join(' / ');
    final key = '${SongSource._norm(name)}|${SongSource._norm(performer)}';
    _close.putIfAbsent(
      key,
      () => SongSourceConfirmation(
        performer.isEmpty ? '你说的是《$name》吗？' : '你说的是 $performer 的《$name》吗？',
        title: name,
        artist: performer,
        sourceLink: page.toString(),
      ),
    );
    return false;
  }

  String failure({
    required bool mediaFailed,
    required bool searched,
    required bool specified,
  }) {
    if (mediaFailed) return '已匹配录音，但没有找到能完整下载并校验的音频';
    if (restricted) return '已找到匹配录音，可查到的版本含会员、付费或仅试听限制';
    if (exact || specified && searched) return '已找到指定录音，但平台未提供可用的完整音频地址';
    if (!searched) return '暂时连不上音乐来源或无法读取资料';
    if (incompleteCatalog) return '部分曲库查询失败，未能确认匹配的歌曲';
    if (ambiguous) return '找到多个相近的歌名，请补充歌手';
    return '没有找到匹配的录音';
  }

  SongSourceConfirmation? get suggestion =>
      !exact && !incompleteCatalog && _close.length == 1
      ? _close.values.first
      : null;
  bool get ambiguous => !exact && _close.length > 1;
}
