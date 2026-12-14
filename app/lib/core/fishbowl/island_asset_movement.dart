part of 'island_wallet.dart';

String? _auctionPhase(Object? change) => switch (change) {
  'frozen' || 'freeze' || 'held' || 'hold' => 'frozen',
  'released' ||
  'release' ||
  'unfrozen' ||
  'unfreeze' ||
  'withdraw' ||
  'withdrawn' => 'released',
  'refund' || 'refunded' => 'refund',
  'settled' || 'sold' || 'paid' => 'paid',
  _ => null,
};

// The official 我的 projection identifies owner bids by auction number.
// Keep only that association. A maximum or a leading bid is never a debit.
final _ownerBidLine = RegExp(
  r'^(A-[0-9]{1,20})\s+[^：:\r\n]{1,128}[：:]主人替你出的[，,]\s*'
  r'最多出\s*[0-9.]+\s*鲸币[，,]\s*现价\s*[0-9.]+\s*鲸币(?:[，,。]|$)',
  multiLine: true,
);

/// Reduce settlement metadata to explicit identities and accounting facts.
/// Never treat a model name, a bid quote, a balance delta or free text as
/// evidence of an owner instruction. Car and plate authority lives in the
/// local dispatch ledger, not in the response payload.
Map<String, Object> _assetContext(
  Object? Function(String) field,
  Object? tag,
  Object? action,
) {
  final verb = IslandWallet._tag(action).replaceFirst(RegExp(r'^isle:'), '');
  final ids = <String, Object>{
    'orderId': ?IslandWallet._identifier(field('order_id')),
    'refundId': ?IslandWallet._identifier(field('refund_id')),
    'originalReceipt': ?IslandWallet._identifier(field('original_receipt_id')),
    'originalOrder': ?IslandWallet._identifier(field('original_order_id')),
  };
  if (const {
    'rent',
    'rent_unit',
    'lease',
    'rent_house',
    'rent_car',
    'walk',
    'drive',
    'park',
    'parking',
    'fuel',
    'refuel',
    'repair',
    'maintenance',
    'insurance',
  }.contains(verb)) {
    return {'ordinaryUse': true};
  }
  final auction = IslandWallet._identifier(
    field('auction_id') ?? field('auction'),
  );
  if (tag != 'auction' &&
      verb != 'bid' &&
      verb != 'withdraw' &&
      !(auction != null &&
          const {'', 'settle', 'refund', 'release'}.contains(verb))) {
    return ids;
  }
  final owner =
      field('by_owner') == true ||
      field('owner_bid') == true ||
      field('bidder') == 'owner';
  // A posted debit is already a charge. Only an explicit hold is frozen.
  final phase =
      _auctionPhase(field('state')) ??
      _auctionPhase(field('auction_state')) ??
      _auctionPhase(field('phase')) ??
      _auctionPhase(verb);
  return {
    ...ids,
    'auctionId': ?auction,
    if (owner) 'ownerAuction': true,
    'auctionPhase': ?phase,
  };
}
