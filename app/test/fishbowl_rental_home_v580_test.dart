import 'dart:convert';

import 'package:ai_companion_localfirst/core/desire/desire_core_policy.dart';
import 'package:ai_companion_localfirst/core/fishbowl/island_rest.dart';
import 'package:ai_companion_localfirst/core/fishbowl/policy/island_policy.dart';
import 'package:ai_companion_localfirst/core/models/desire_state.dart';
import 'package:flutter_test/flutter_test.dart';

const _zero = {'canSpend': false, 'coinLeft': '0'};
const _offers = {
  'packet': {
    'isle': {
      'ask': {
        'offers': [
          {'do': 'rent_unit', 'unit': 1, 'kind': 'bed', 'free': true},
          {'do': 'rent_unit', 'unit': 2, 'kind': 'bed', 'total_coin': 14},
          {'do': 'rent_unit', 'unit': 3, 'kind': 'stall', 'free': true},
          {'do': 'rent_unit', 'kind': 'bed', 'days': 7, 'free': true},
          {'ref': 'room', 'kind': 'stall'},
          {'do': 'rent_unit', 'unit': 1, 'kind': 'stall', 'expired': true},
        ],
      },
    },
  },
};

IslandVerdict _submit(
  Map<String, dynamic> world, {
  Map<String, dynamic> profile = const {},
}) => IslandPolicy.evaluate(
  'wire',
  'isle/act',
  {'world': world},
  profile: profile,
  context: _offers,
);

void main() {
  test('a free bed and the existing residence work at zero daily budget', () {
    for (final world in [
      {'do': 'live', 'building': 'B-0001'},
      {'do': 'rent_unit', 'unit': '1', 'days': 90},
      {'do': 'rent_unit', 'kind': 'bed', 'days': 7},
    ]) {
      final result = _submit(world, profile: _zero);
      expect(result.blocked, isFalse);
      expect(result.payload['world'], same(world));
      expect(result.charge, isNull);
    }
  });

  test('only the matching official bed quote uses the normal allowance', () {
    const world = {'do': 'rent_unit', 'unit': 2, 'days': 7, 'free': true};
    final exact = _submit(world, profile: {'coinLeft': 14});
    expect(exact.blocked, isFalse);
    expect(exact.charge?['coin'], '14');
    expect(
      _submit(world, profile: {'coinLeft': 13}).reasons.single,
      contains('B01'),
    );
    expect(_submit(world, profile: _zero).blocked, isTrue);
    final unknown = _submit({'do': 'rent_unit', 'unit': 4, 'kind': 'bed'});
    expect(unknown.blocked, isFalse);
    expect(unknown.charge?['kind'], 'open');
    final differentTerm = _submit({
      'do': 'rent_unit',
      'kind': 'bed',
      'days': 30,
    });
    expect(differentTerm.charge?['kind'], 'open');
  });

  test(
    'the App does not validate the lease term or parse narrative intent',
    () {
      for (final days in [1, 7, 90, 120]) {
        final world = {
          'do': 'rent_unit',
          'days': days,
          'kind': 'bed',
          'note': '看看整栋楼的商铺',
        };
        final result = IslandPolicy.evaluate('tool', 'fishbowl_isle_act', {
          'world': jsonEncode(world),
        });
        expect(result.blocked, isFalse);
        expect(result.payload['world'], jsonEncode(world));
      }
      expect(_submit({'do': 'look', 'kind': 'stall'}).blocked, isFalse);
    },
  );

  test(
    'a commercial listing or offering a unit remains an asset operation',
    () {
      for (final world in [
        {'do': 'offer_unit', 'kind': 'bed'},
        {'do': 'lease_building'},
        {'do': 'rent_unit', 'kind': 'stall'},
        {'do': 'rent_unit', 'unit': 3, 'kind': 'bed'},
        {'do': 'rent_unit', 'ref': 'room'},
        {'do': 'act', 'what': 'rent_unit', 'unit_kind': 'stall'},
      ]) {
        expect(
          _submit(world).reasons.single,
          contains('A01'),
          reason: '$world',
        );
      }
    },
  );

  test(
    'declining a stall keeps a home and sleep plan even with zero budget',
    () {
      const home = [
        {'do': 'home'},
        {'do': 'rest'},
        {'do': 'sleep'},
      ];
      final result = IslandPolicy.evaluate('turn', 'agency', {
        'plan': {
          'stops': [
            {'do': 'rent_unit', 'kind': 'stall'},
            ...home,
          ],
        },
      }, profile: _zero);
      expect(result.blocked, isFalse);
      expect(result.reasons.single, contains('A01'));
      expect(result.payload['plan']['stops'], home);
      expect(result.charge, isNull);
    },
  );

  test(
    'the evening hint yields to commitments and respects actual housing',
    () {
      String cue(int hour, {double fatigue = 0}) => islandDriveCue({
        DriveKey.fatigue: fatigue,
        DriveKey.social: 0.8,
      }, now: DateTime(2026, 12, 14, hour));
      for (final hour in [1, 10, 19]) {
        expect(cue(hour, fatigue: 0.76), contains('朋友'));
      }
      expect(cue(21), contains('朋友'));
      expect(
        cue(20, fatigue: DesireCorePolicy.fatigueCompetitionFloor),
        contains('sleep'),
      );
      final evening = cue(22);
      for (final needle in [
        '约定',
        '行程',
        '限时',
        '民宿',
        '已租床位',
        'sleep',
        '不为回家另租房',
      ]) {
        expect(evening, contains(needle));
      }
      expect(evening, isNot(contains('B-')));
      expect(islandDriveCue({}), isEmpty);
      expect(islandDriveCue({DriveKey.curiosity: 1}), contains('探索'));
    },
  );
}
