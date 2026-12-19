import 'dart:convert';

import 'package:ai_companion_localfirst/core/immersive/room_art_engine.dart';
import 'package:ai_companion_localfirst/core/immersive/room_art_settings.dart';
import 'package:flutter_test/flutter_test.dart';

const _people = <ArtMap>[
  {
    'id': 'whale',
    'name': '小鲸鱼',
    'profile': '成年鲸鱼娘',
    'appearance': 'blue hair, blue eyes',
    'defaultOutfit': ['navy dress', 'off shoulder'],
    'startingOutfit': ['navy dress', 'off shoulder'],
    'outfitReset': false,
    'revision': 12,
  },
  {
    'id': '@player',
    'name': '玩家',
    'profile': '成年玩家',
    'startingOutfit': ['jacket'],
    'defaultOutfit': ['jacket'],
  },
];

ArtMap _one(int at, {List<String>? visible, String action = 'smiling'}) => {
  'after': at,
  'people': [
    <String, dynamic>{
      'id': 'whale', 'slot': 1, 'type': 'girl',
      if (visible != null) 'visibleClothes': visible,
    },
  ],
  'prompt': 'Scene Composition: solo, 1girl, park; '
      'Character 1 Prompt: girl, $action;',
};

ArtMap _parse(
  List<ArtMap> frames, {
  List<ArtMap> changes = const [],
  List<ArtMap> people = _people,
  int limit = 2,
}) {
  final data = jsonDecode(jsonEncode({
    'scenes': frames, 'outfitChanges': changes,
  })) as ArtMap;
  return RoomArtEngine.parse(data, people, 2, 6, limit);
}

ArtMap _change(int at, List<String> clothes) => {
  'after': at, 'id': 'whale', 'clothes': clothes,
};

ArtMap _pair() => {
  'after': 4,
  'people': [
    {'slot': 2, 'id': 'whale', 'type': 'girl'},
    {'slot': 1, 'id': '@player', 'type': 'boy'},
  ],
  'prompt': 'Scene Composition: 2people, 1boy, 1girl, rain, umbrella; '
      'Character 1 Prompt: boy, waving | centers: 0.3, 0.5; '
      'Character 2 Prompt: girl, smiling, 1.3::smiling::, looking up; '
      'Character 2 UC: red eyes;',
};

void main() {
  test('split batch preserves offscreen changes and crop without leaking outfits', () {
    final batch = _parse([_one(5), _one(2, visible: ['sleeve']), _one(5)],
        changes: [
          _change(6, ['yellow coat']),
          _change(1, ['navy shirt']),
          _change(4, ['blue jacket', 'jeans']),
          _change(7, ['outside']),
        ]);
    final frames = batch['scenes'];
    expect(frames, hasLength(2));
    expect(frames[0]['after'], 2);
    expect(frames[0]['chars'][0]['outfit'], ['sleeve']);
    expect(frames[1]['chars'][0]['outfit'], ['blue jacket', 'jeans']);
    expect(batch['endingOutfits'], [
      {'id': 'whale', 'clothes': ['yellow coat'], 'revision': 12},
      {'id': '@player', 'clothes': ['jacket'], 'revision': 0},
    ]);
    final empty = _parse([], changes: [_change(4, [])]);
    expect(empty['scenes'], isEmpty);
    expect(empty['endingOutfits'][0]['clothes'], isEmpty);
    final capped = _parse([_one(2), _one(3)], limit: 1,
        changes: [_change(4, ['hoodie'])]);
    expect(capped['scenes'], hasLength(1));
    expect(capped['endingOutfits'][0]['clothes'], ['hoodie']);
  });

  test('new outfit revision blocks stale changes until the story updates it', () {
    final batch = _parse(
      [_one(2, visible: ['old coat']), _one(4)],
      changes: [_change(1, ['old coat']), _change(3, ['white shirt'])],
      people: [{..._people.first, 'outfitReset': true}],
    );
    final frames = batch['scenes'];
    expect(frames[0]['chars'][0]['outfit'], ['navy dress', 'off shoulder']);
    expect(frames[1]['chars'][0]['outfit'], ['white shirt']);
  });

  test('role validation rejects mismatched counts, invalid slots and identities', () {
    for (final bad in [
      _one(7),
      {..._one(2), 'prompt': 'Scene Composition: 2girls; Character 1 Prompt: smile;'},
      {..._one(2), 'prompt': 'Scene Composition: solo; Character 2 Prompt: smile;'},
      {..._one(2), 'prompt': 'Scene Composition: solo; Character 1 Prompt: smile; Character 1 Prompt: walk;'},
      {..._one(2), 'people': [{'id': 'stranger', 'slot': 1}]},
      {..._pair(), 'people': [{'id': 'whale', 'slot': 1}, {'id': 'whale', 'slot': 2}]},
    ]) {
      expect(() => _parse([bad]), throwsFormatException);
    }
    expect(() => RoomArtEngine.parse({}, _people, 1, 1, 1), throwsFormatException);
  });

  test('five tiers retain original probabilities and reply-local repeat rules', () {
    int tier(String outfit, {int? last, double roll = 0}) =>
        RoomArtEngine.exposure({
          'chars': [
            <String, dynamic>{'outfit': ['navy dress']},
            <String, dynamic>{'outfit': [outfit]},
          ],
        }, last, roll: roll);
    expect(tier('coat', roll: .649999), 0);
    expect(tier('coat', roll: .65), 1);
    expect(tier('coat', roll: .899999), 1);
    expect(tier('coat', roll: .9), 2);
    expect(tier('blouse'), 1);
    expect(tier('swimsuit'), 2);
    expect(tier('swimsuit', roll: .95), 3);
    expect(tier('off shoulder'), 3);
    expect(tier('off-shoulder sleeves'), 3);
    expect(tier('off shoulder', last: 3), 2);
    expect(tier('coat', last: 0), 1);
    expect(tier('nude', last: 4), 4);
    expect(tier('completely_nude', roll: .9), 4);
  });

  test('both whale presets retain the original off-shoulder tier and their style', () {
    final inputs = <String>{};
    for (final id in ['cute', 'mature']) {
      final cfg = RoomArtSettings.normalize({'style': id});
      final outfit = (cfg['outfit'] as String).split(', ');
      final frame = _parse([_one(3)], people: [
        {
          ..._people.first,
          'appearance': cfg['look'],
          'defaultOutfit': outfit,
          'startingOutfit': outfit,
        },
      ])['scenes'][0] as ArtMap;
      frame['exposureLevel'] = RoomArtEngine.exposure(frame, null, roll: .5);
      expect(frame['exposureLevel'], 3);
      final input = RoomArtEngine.imageBody(cfg, frame, 42)['input'] as String;
      expect(input, contains('blue eyes'));
      expect(input, contains('off shoulder'));
      expect(input, contains('artist:'));
      expect(input, contains('adult proportions'));
      inputs.add(input);
    }
    expect(inputs, hasLength(2));
  });

  test('v4 role order, weights, UC alignment, no fixed coordinates and legacy body', () {
    final frame = _parse([_pair()])['scenes'][0] as ArtMap;
    frame['exposureLevel'] = RoomArtEngine.exposure(frame, null, roll: .2);
    final body = RoomArtEngine.imageBody({
      'model': 'nai-diffusion-4-5-full', 'artists': 'artist:test',
      'negative': 'multiple people, group, error', 'quality': true,
    }, frame, 72);
    final params = body['parameters'];
    final caption = params['v4_prompt']['caption'];
    final roles = caption['char_captions'];
    final negatives = params['v4_negative_prompt']['caption'];
    expect(caption['base_caption'], body['input']);
    expect(body['input'], contains('2people, 1girl, 1boy, rain, umbrella'));
    expect(body['input'], contains('artist:test'));
    expect(body['input'], isNot(contains('blue hair')));
    expect(params['negative_prompt'], isNot(contains('multiple people')));
    expect(params['negative_prompt'], contains('error'));
    expect(params['seed'], 72);
    expect(params['params_version'], 3);
    expect(params['use_coords'], isFalse);
    expect(params['v4_prompt']['use_order'], isTrue);
    expect(roles, hasLength(2));
    expect(roles[0]['char_caption'], contains('waving'));
    expect(roles[0]['char_caption'], isNot(contains('centers')));
    expect(roles[0]['char_caption'], isNot(contains('blue hair')));
    expect(roles[1]['char_caption'], contains('blue hair'));
    expect(roles[1]['char_caption'], contains('1.3::smiling::'));
    expect(roles[1]['char_caption'], isNot(contains(', smiling,')));
    expect(negatives['char_captions'][0]['char_caption'], '');
    expect(negatives['char_captions'][1]['char_caption'], 'red eyes');
    expect(params['characterPrompts'][1]['prompt'], roles[1]['char_caption']);
    expect(roles[1]['centers'], [{}]);
    final older = RoomArtEngine.imageBody({'model': 'nai-diffusion-3'}, frame, 1);
    expect(older['input'], contains('blue hair'));
    expect(older['parameters']['v4_prompt'], isNull);
    final newer = RoomArtEngine.imageBody({'model': 'nai-diffusion-5'}, frame, 1);
    expect(newer['parameters']['params_version'], 4);
  });

  test('override only changes this frame, retains props and can restore', () {
    final source = _parse([_one(2)])['scenes'][0] as ArtMap;
    final old = source['chars'][0] as ArtMap;
    final change = RoomArtEngine.applyOutfit(old, 'custom', ['red jacket']);
    final snapshot = jsonEncode(change);
    final body = RoomArtEngine.imageBody(
      {'negative': 'alternate costume, 1.3::jacket, error::'},
      {...source, 'chars': [change], 'scene': 'park, dress on a chair',
        'exposureLevel': 0},
      7,
    );
    expect(body['input'], contains('red jacket'));
    expect(body['input'], contains('dress on a chair'));
    expect(body['input'], isNot(contains('navy dress')));
    expect(body['input'], contains('fully clothed'));
    expect(body['parameters']['negative_prompt'], contains('1.3::error::'));
    expect(body['parameters']['negative_prompt'], isNot(contains('alternate costume')));
    expect(jsonEncode(change), snapshot);
    final second = RoomArtEngine.applyOutfit(change, 'nude', []);
    final restored = RoomArtEngine.applyOutfit(second, 'original', []);
    expect(restored['outfit'], old['outfit']);
    expect(restored['outfitOverride'], isFalse);
  });

  test('require adult illustrated subjects at planning and again before drawing', () {
    for (final word in ['teenager', 'chibi', '17-year-old', 'age 16', 'photorealistic']) {
      expect(() => _parse([_one(2, action: word)]), throwsFormatException);
    }
    final extra = <String, dynamic>{'id': '@extra1', 'slot': 1, 'name': '旅客'};
    final raw = {..._one(2), 'people': [extra]};
    expect(() => _parse([raw]), throwsFormatException);
    extra['adult'] = true;
    final frame = _parse([raw])['scenes'][0] as ArtMap;
    expect(() => RoomArtEngine.imageBody({'artists': 'realistic'}, frame, 1),
        throwsFormatException);
  });
}
