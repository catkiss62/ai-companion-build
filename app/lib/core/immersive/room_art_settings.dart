import '../illustration/whale_presets.dart';
import 'room_art_engine.dart' show ArtMap;

/// The room owns its prompts. Credentials and model stay in SecureConfig.
/// Mirror the service's flat request keys without losing the inactive preset.
abstract final class RoomArtSettings {
  static const styles = {'cute': '可爱画风', 'mature': '成熟画风'};
  static const modes = {'off': '关闭', 'manual': '手动', 'auto': '自动'};
  static const promptFields = {
    'Look': '小鲸鱼外观',
    'Outfit': '默认穿着',
    'Artists': '画风与画师',
    'Negative': '负面提示词',
  };

  // Character traits, clothing and global style are separate in NovelAI V4.
  // Counts and framing come from each scene, never the old single-person shot.
  static const _clothes = {
    'white maid headdress, frilled headdress, maid',
    'calf-length navy maid dress',
    'pleated white bodice',
    'puff shoulders and fitted long sleeves',
    'fitted navy waist with two rows of gold buttons',
    'gold embroidery along the skirt hem',
    'white ruffled apron with a small blue whale emblem',
    'large white bow at the back',
    'white stockings',
    'navy mary janes',
    'off shoulder',
    'off-shoulder sleeves',
    'boat neck',
    'lace-trimmed straps',
  };

  static ArtMap _preset(String id) {
    final preset = whaleIllustrationPresets[id]!;
    final look = <String>['adult woman', 'adult proportions'];
    final artists = <String>['anime illustration'];
    final outfit = <String>[];
    const framing = {'1girl', 'solo', 'full body', '0.7::close-up::'};
    const build = {'b cup', 'cleavage', 'medium breasts, large breasts'};
    var character = false;
    for (final tag in preset.positive) {
      if (tag == '1girl') character = true;
      if (framing.contains(tag)) continue;
      if (_clothes.contains(tag)) {
        outfit.add(tag);
      } else if (character || build.contains(tag)) {
        look.add(tag);
      } else {
        artists.add(tag);
      }
      if (tag == 'lace-trimmed straps') character = false;
    }
    artists.addAll(preset.artists);
    final negative = {
      'lowres', 'bad anatomy', 'bad hands', 'extra fingers', 'missing fingers',
      'missing limbs', 'extra limbs', 'fused fingers', 'distorted face',
      'text', 'signature', 'watermark', 'jpeg artifacts', 'worst quality',
      'low quality',
      ...preset.negative.where((tag) => !const {
        'nsfw', 'mature body', 'adult proportions', 'large breasts',
        'long legs', 'tall stature',
      }.contains(tag)),
    };
    return {
      '${id}Look': look.join(', '),
      '${id}Outfit': outfit.join(', '),
      '${id}Artists': artists.join(', '),
      '${id}Negative': negative.join(', '),
    };
  }

  static final _base = <String, dynamic>{
    'mode': 'off',
    'style': 'cute',
    'playerLook': '',
    'width': 832,
    'height': 1216,
    'steps': 23,
    'scale': 5.0,
    'sampler': 'k_euler_ancestral',
    'noise': 'karras',
    'quality': true,
    for (final id in styles.keys) ..._preset(id),
  };

  static ArtMap defaults() => normalize({});

  static ArtMap normalize(ArtMap saved) {
    final cfg = {..._base};
    if (modes.containsKey(saved['mode'])) cfg['mode'] = saved['mode'];
    if (styles.containsKey(saved['style'])) cfg['style'] = saved['style'];
    if (saved['quality'] is bool) cfg['quality'] = saved['quality'];
    for (final key in ['width', 'height', 'steps']) {
      final n = int.tryParse('${saved[key]}');
      if (n == null) continue;
      if (key == 'steps' ? (n >= 1 && n <= 100)
          : (n >= 64 && n <= 4096 && n % 64 == 0)) {
        cfg[key] = n;
      }
    }
    final scale = double.tryParse('${saved['scale']}');
    if (scale != null && scale >= 0.1 && scale <= 30) cfg['scale'] = scale;
    for (final key in ['noise', 'sampler', 'playerLook']) {
      final value = saved[key];
      if (value is String && value.trim().isNotEmpty) cfg[key] = value.trim();
    }
    for (final field in promptFields.keys) {
      final active = '${cfg['style']}$field';
      final flat = field.toLowerCase();
      for (final id in styles.keys) {
        final key = '$id$field';
        final value = saved[key] ?? (key == active ? saved[flat] : null);
        if (value is String && (field != 'Look' || value.trim().isNotEmpty)) {
          cfg[key] = value.trim();
        }
      }
      cfg[flat] = cfg[active];
    }
    return cfg;
  }
}
