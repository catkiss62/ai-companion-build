import 'package:flutter/material.dart';

import '../../core/presentation/whale_motion.dart';
import '../../widgets/microphone_icon.dart';
import 'singing_request.dart';
import 'singing_time_fields.dart';
import 'song_source.dart';

typedef SubmitSongRequest =
    Future<bool> Function(
      String text,
      SingingRequest request,
      VoidCallback onAccepted,
    );

Future<void> showSingingRequestPanel(
  BuildContext context, {
  required SubmitSongRequest onSubmit,
  SingingRequest? groupRequest,
}) async {
  FocusManager.instance.primaryFocus?.unfocus(
    disposition: UnfocusDisposition.scope,
  );
  await showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) =>
        _SongRequestPanel(onSubmit: onSubmit, groupRequest: groupRequest),
  );
}

class _SongRequestPanel extends StatefulWidget {
  const _SongRequestPanel({required this.onSubmit, this.groupRequest});
  final SingingRequest? groupRequest;
  final SubmitSongRequest onSubmit;

  @override
  State<_SongRequestPanel> createState() => _SongRequestPanelState();
}

class _SongRequestPanelState extends State<_SongRequestPanel> {
  final _title = TextEditingController();
  final _linkTitle = TextEditingController();
  final _artist = TextEditingController();
  final _share = TextEditingController();
  bool _linkTab = false, _aCappella = false, _sending = false;
  String _segment = 'full', _start = '', _end = '';
  String? _error;

  @override
  void initState() {
    super.initState();
    final song = widget.groupRequest;
    if (song == null) return;
    _title.text = _linkTitle.text = song.title;
    _artist.text = song.artist;
    _share.text = song.sourceLink;
    _linkTab = song.sourceLink.isNotEmpty;
    _aCappella = song.aCappella;
    _segment = song.segmentMode;
    if (_segment == 'custom') {
      _start = formatSingingTime(song.segmentStartMs);
      _end = formatSingingTime(song.segmentEndMs);
    }
  }

  @override
  void dispose() {
    _title.dispose();
    _linkTitle.dispose();
    _artist.dispose();
    _share.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    if (_sending) return;
    final title = (_linkTab ? _linkTitle : _title).text.trim();
    final artist = _linkTab ? '' : _artist.text.trim();
    String link = '';
    if (_linkTab) {
      try {
        link = SongSource.normalizeShare(_share.text.trim());
      } on FormatException catch (error) {
        setState(() => _error = error.message);
        return;
      }
    } else if (title.isEmpty) {
      setState(() => _error = '请输入歌名。');
      return;
    }
    final range = _segment == 'custom'
        ? SingingTimeFields.range(_start, _end)
        : null;
    if (_segment == 'custom' && range == null) {
      setState(() => _error = SingingTimeFields.invalidRange);
      return;
    }
    final request = SingingRequest(
      title,
      artist: artist,
      sourceLink: link,
      aCappella: _aCappella,
      styleSpecified: true,
      forceNew: widget.groupRequest?.forceNew ?? false,
      pitchMode: widget.groupRequest?.pitchMode ?? 'original',
      pitchSpecified: widget.groupRequest?.pitchSpecified ?? false,
      segmentMode: _segment,
      segmentStartMs: range?.startMs ?? 0,
      segmentEndMs: range?.endMs ?? 0,
    );
    setState(() {
      _sending = true;
      _error = null;
    });
    void closeAfterCommit() {
      // The turn is durable before model generation finishes. A later callback
      // must not close whichever route the user opened since.
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.pop(context);
      }
    }

    try {
      final accepted = await widget.onSubmit(
        request.panelText,
        request,
        closeAfterCommit,
      );
      if (accepted) {
        closeAfterCommit();
      } else if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        setState(() {
          _sending = false;
          _error = '点歌未送达，请稍后重试。';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _sending = false;
          _error = '点歌未送达，请稍后重试。';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
    child: SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(19, 0, 19, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    widget.groupRequest == null ? '点歌' : '确认群点歌音源',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                IconButton(
                  tooltip: widget.groupRequest == null ? '返回聊天' : '保留申请并返回',
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            if (widget.groupRequest != null)
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text('可以换歌手或粘贴翻唱链接。确认后才会制作并发回原群。'),
              ),
            _SongOptions<bool>(
              labels: const {false: '按歌名', true: '分享链接'},
              selected: _linkTab,
              onSelected: (value) {
                FocusScope.of(context).unfocus();
                setState(() {
                  _linkTab = value;
                  _error = null;
                });
              },
            ),
            const SizedBox(height: 16),
            if (_linkTab) ...[
              TextField(
                controller: _share,
                minLines: 2,
                maxLines: 4,
                maxLength: 2048,
                decoration: const InputDecoration(
                  labelText: '歌曲链接或 BV 号',
                  hintText: '可直接粘贴网易云或 B 站的分享文字',
                  counterText: '',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _linkTitle,
                maxLength: 72,
                decoration: const InputDecoration(
                  labelText: '歌名（选填）',
                  hintText: '填写后，用这个歌名保存和点播',
                  counterText: '',
                ),
              ),
            ] else ...[
              TextField(
                controller: _title,
                maxLength: 72,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: '歌名',
                  counterText: '',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _artist,
                maxLength: 32,
                decoration: const InputDecoration(
                  labelText: '歌手（选填）',
                  counterText: '',
                ),
              ),
            ],
            const SizedBox(height: 16),
            _SongOptions<String>(
              labels: const {'full': '整首', 'chorus': '副歌', 'custom': '自选片段'},
              selected: _segment,
              onSelected: (value) => setState(() {
                _segment = value;
                _error = null;
              }),
            ),
            if (_segment == 'custom')
              SingingTimeFields(
                start: _start,
                end: _end,
                onStart: (v) => _start = v,
                onEnd: (v) => _end = v,
              ),
            const SizedBox(height: 8),
            _SongOptions<bool>(
              labels: const {false: '带伴奏', true: '清唱'},
              selected: _aCappella,
              onSelected: (value) => setState(() => _aCappella = value),
            ),
            if (_error case final message?)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  message,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            const SizedBox(height: 14),
            FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size(0, 50)),
              icon: const MicrophoneIcon(),
              label: Text(
                _sending
                    ? '正在发送…'
                    : widget.groupRequest == null
                    ? '发送点歌'
                    : '确认制作',
              ),
              onPressed: _sending ? null : _send,
            ),
          ],
        ),
      ),
    ),
  );
}

class _SongOptions<T> extends StatelessWidget {
  const _SongOptions({
    required this.labels,
    required this.selected,
    required this.onSelected,
  });

  final Map<T, String> labels;
  final T selected;
  final ValueChanged<T> onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final duration = WhaleMotion.duration(context, 150);
    const pill = BorderRadius.all(Radius.circular(11));
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final item in labels.entries)
                Expanded(
                  child: Semantics(
                    selected: selected == item.key,
                    inMutuallyExclusiveGroup: true,
                    button: true,
                    child: AnimatedContainer(
                      duration: duration,
                      decoration: BoxDecoration(
                        color: selected == item.key
                            ? Color.alphaBlend(
                                colors.primary.withAlpha(53),
                                colors.surfaceContainerHigh,
                              )
                            : Colors.transparent,
                        borderRadius: pill,
                      ),
                      child: Material(
                        type: MaterialType.transparency,
                        child: InkWell(
                          borderRadius: pill,
                          onTap: () => onSelected(item.key),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: 44),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 7,
                              ),
                              child: Center(
                                child: Text(
                                  item.value,
                                  textAlign: TextAlign.center,
                                  style: theme.textTheme.labelLarge?.copyWith(
                                    color: selected == item.key
                                        ? colors.onSurface
                                        : colors.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
