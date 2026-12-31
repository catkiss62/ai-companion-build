import 'dart:convert';
import 'package:ai_companion_localfirst/core/mcp/cedar_toy_activity.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_shared_play.dart';
import 'package:ai_companion_localfirst/core/wishes/companion_wish.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ai_companion_localfirst/core/wishes/wish_continuation.dart';

void main() {
  final start = DateTime(2026, 11, 1);
  final wish = CompanionWish(id: 'pet', goal: '想看看你遇到的猫', reason: '',
    route: 'user', criterion: '拍张猫的照片给我看', completionKind: 'user_photo',
    createdAt: start, updatedAt: start);
  final proposal = WishEvidence(id:'offer', kind:'user_text', text:'附近没有猫，改看狗可以吗？',
    at:start.add(const Duration(hours:12)));
  final assent = WishEvidence(id: 'yes', kind: 'assistant_text', proposalIds:['offer'], text: '行，就用狗狗照片实现这个愿望。',
    at: start.add(const Duration(days: 1)));
  final delivery = WishEvidence(id: 'photo', kind: 'user_photo', text: '路边的狗狗',
    vision: '路边的狗狗', at: start.add(const Duration(days: 2)));
  CompanionWish review(List<WishEvidence> evidence, {String result = 'photo', bool observed = true}) {
    return WishPolicy.apply(wishes: [wish], evidence: [proposal,...evidence], canGenerate: false,
      catalogIds: {}, now: start.add(const Duration(days: 4)), payload: {
        'updates': [
          {'id': wish.id, 'state': 'completed', 'same_target': false, 'confidence': .96,
           'observed': observed, 'evidence_id': result, 'quote': '路边的狗狗',
           'agreement': {'evidence_id': 'yes', 'quote': assent.text, 'proposal_id':proposal.id}}
        ]
      }).single;
  }

  test('旧电影愿望保留原要求，协商后交付和回应都齐才结案', () {
    final w = CompanionWish(id:'movie', goal:'想和你各挑一部纪录片', reason:'',
      criterion:'你和我各自实际看完一部纪录片后聊聊', route:'user', completionKind:'user_text',
      createdAt:start, updatedAt:start);
    expect(w.needsParticipationAgreement, isTrue);
    expect(CompanionWish.needsIndependentViewing('你看完电影，告诉我最喜欢的一幕，我和你聊聊'),isFalse);
    WishEvidence line(String id,String kind,String words,int h,[List<String> previous=const []]) =>
        WishEvidence(id:id,kind:kind,text:words,at:start.add(Duration(hours:h)),proposalIds:previous);
    final offer=line('p','user_text','改成我讲一段你来聊可以吗？',1),
        yes=line('a','assistant_text','好，我就听你讲再聊。',2,['p']),
        share=line('chat:s','user_text','小象过河时我想起老家。',3),
        reply=line('r','assistant_text','原来那条河让你想家了。',4,['chat:s']);
    CompanionWish check(List<WishEvidence> items, {CompanionWish? target, String? closingQuote, Map? followup, Map? continuation, Map? agreement, String? actualQuote}) => WishPolicy.apply(wishes:[target ?? w],evidence:items,
      catalogIds:{},canGenerate:false,now:start.add(const Duration(days:1)),payload:{'updates':[
        {'id':w.id,'state':'completed','observed':true,'confidence':.98,'same_target':false,
         'evidence_id':'chat:s','quote':actualQuote ?? share.text,'progress':'你讲了渡河的一幕，我们聊了它为什么让你想家。',
         'agreement':agreement ?? {'proposal_id':'p','evidence_id':'a','quote':yes.text},'closing_reply_id':'r', if (followup != null) 'closing_followup': followup, if (continuation != null) 'closing_continuation': continuation, if (closingQuote != null) 'closing_quote': closingQuote}]}).single;
    expect(check([offer,yes,share]).active,isTrue);
    final done=check([offer,yes,share,reply]);
    expect(done.state,'completed'); expect(done.criterion,w.criterion);
    expect(done.evidenceIds,containsAll(['p','a','chat:s','r']));
    final late = line('r','assistant_text','那条河在你心里连着老家。',8);
    final pinned = w.recordNote(const WishNote(WishNote.companionReply,['chat:s','r']), late.at);
    final sources = [share, offer, yes, late];
    expect(check(sources, closingQuote: late.text).active, isTrue);
    expect(check(sources, target: pinned, closingQuote: '以后再说').active, isTrue);
    expect(check(sources, target: pinned, closingQuote: late.text).state, 'completed');
    final cue = line('q','user_text','你怎么看那条河？',7);
    final answer = WishEvidence(id:'r', kind:'assistant_text', at:late.at, text:late.text,
        pairedUserId:cue.id, proposalIds:[cue.id], ownSpeechOnly:true);
    final saved = w.recordNote(const WishNote('delivery',['chat:s']), share.at);
    final ordinary = [offer,yes,share,cue,answer];
    final ref = {'id':cue.id,'quote':cue.text};
    expect(check(ordinary,target:saved,followup:ref,closingQuote:answer.text).state,'completed');
    expect(check(ordinary,target:w,followup:ref,closingQuote:answer.text).active,isTrue);
    expect(check(ordinary,target:saved,followup:{'id':'p','quote':offer.text},closingQuote:answer.text).active,isTrue);
    expect(check(ordinary,target:saved,followup:{'id':'q','quote':'无关的追问'},closingQuote:answer.text).active,isTrue);
    expect(check(ordinary,target:saved,followup:ref,closingQuote:'并未实际说过的答复').active,isTrue);
    final link = '昨天欠你的下半段', observation = '小象回头等妈妈才过河。';
    final resumed = WishEvidence(id:'r', kind:'assistant_text', at:late.at,
        text:'$link。$observation', proactive:true);
    final progress = saved.recordNote(const WishNote('progress',['a']),yes.at);
    final bridge = {'id':'a','quote':yes.text,'link_quote':link};
    final independent = [offer,yes,share,resumed];
    expect(check(independent,target:progress,continuation:bridge,closingQuote:observation).state,'completed');
    expect(check(independent,target:saved,continuation:bridge,closingQuote:observation).active,isTrue);
    expect(check(independent,target:progress,continuation:bridge,closingQuote:link).active,isTrue);
    expect(check(independent,target:progress,continuation:{...bridge,'quote':'无关的旧话'},closingQuote:observation).active,isTrue);
    final herOffer = line('p','assistant_text','我们改成聊聊小象过河，好吗？',1);
    final userYes = line('a','user_text','可以，就聊那条河。',2,['p']);
    final reversed = {'proposal_id':'p','proposal_quote':herOffer.text,'evidence_id':'a','quote':userYes.text};
    expect(check([herOffer,userYes,share,reply],agreement:reversed).state,'completed');
    final otherTurn = line('a','user_text',userYes.text,2,['other']);
    expect(check([herOffer,otherTurn,share,reply],agreement:reversed).active,isTrue);

    final acceptsAndShares = line('chat:s','user_text','可以，就聊那条河。小象过河时我想起老家。',3,['p']);
    final acceptance = {...reversed,'evidence_id':'chat:s','quote':acceptsAndShares.text,'acceptance_quote':'可以，就聊那条河。'};
    expect(check([herOffer,acceptsAndShares,reply],agreement:acceptance).state,'completed');
    expect(check([herOffer,acceptsAndShares,reply],agreement:acceptance,actualQuote:'可以，就聊那条河。').active,isTrue);
    final combined = line('chat:s','user_text','改聊这条河好吗？小象过河时我想起老家。',3);
    final accepts = line('a','assistant_text',yes.text,4,['chat:s']);
    final joint = {'proposal_id':'chat:s','proposal_quote':'改聊这条河好吗？','evidence_id':'a','quote':accepts.text};
    final together = [combined,accepts,cue,answer];
    expect(check(together,target:saved,agreement:joint,followup:ref,closingQuote:answer.text).state,'completed');
    expect(check(together,target:saved,agreement:{...joint,'proposal_quote':share.text},
        followup:ref,closingQuote:answer.text).active,isTrue);
    final fullReply = line('r','assistant_text','好，就聊这条河。那条河在你心里连着老家。',4,['chat:s']);
    final both = {...joint,'evidence_id':'r','quote':fullReply.text,'acceptance_quote':'好，就聊这条河。'};
    expect(check([combined,fullReply],agreement:both,closingQuote:'那条河在你心里连着老家。').state,'completed');
    expect(check([combined,fullReply],agreement:both,closingQuote:'好，就聊这条河。').active,isTrue);
    final earlyShare = line('chat:s','user_text',share.text,1);
    final laterOffer = line('p','user_text',offer.text,3);
    final laterYes = line('a','assistant_text',yes.text,4,['p']);
    expect(check([earlyShare,laterOffer,laterYes,late], target:pinned, closingQuote:late.text).state,'completed');
    expect(check([earlyShare,laterOffer,late], target:pinned, closingQuote:late.text).active,isTrue);
  });

  test('书签接续沿用旧存档，每条用户交付只接续一次，互动加分有上限', () {
    final now = start.add(const Duration(days: 2));
    final w = CompanionWish(id:'shared', goal:'互换看法', reason:'', criterion:'双方说出自己的解法',
        route:'user', completionKind:'user_text', createdAt:start, updatedAt:start, expressedAt:start,
        notes:const [WishNote('delivery',['chat:user'])]);
    expect(CompanionWish.fromJson(w.toJson()).mayContinue(now), isTrue);
    expect(w.copyWith(contactAttemptAt:now).mayContinue(now),isFalse);
    expect(w.copyWith(state:'paused',manualHold:true).mayContinue(now),isFalse);
    final sent = w.recordNote(const WishNote(WishNote.companionReply,['chat:user','chat:assistant']),now);
    final restored = CompanionWish.fromJson(sent.toJson());
    expect(restored.mayContinue(now.add(const Duration(days:2))), isFalse);
    expect(restored.linksReply('chat:user','chat:assistant'),isTrue);
    expect(restored.linksReply('chat:other','chat:assistant'),isFalse);
    expect(WishNote.kinds.contains(WishNote.companionReply),isFalse);
    expect(WishContinuation.score(w,now,1,.3)-WishContinuation.score(w,now,.3,.3),
        closeTo(.03,.000001));
  });

  test('共玩只采同房同局的双方实际操作，单方、跨局和待提交都不足', () {
    final now=start.add(const Duration(hours:2));
    List<WishEvidence> run(List<Map<String,Object?>> rows) {
      final event=CedarGameEvent(id:'game-event',kind:'outcome',createdAt:now,
        summary:jsonEncode({'room_id':'room','events':rows}));
      final game=CedarGameSession(id:'session',gameId:'puzzle',guide:'',guideComplete:false,
        mode:CedarParticipationMode.coPlay,phase:CedarActivityPhase.active,updatedAt:now,events:[event]);
      return WishSharedPlay.collect(game,now);
    }
    final user=<String,Object?>{'role':'human','round_id':'one','answer':'蓝色信封','at':start.add(const Duration(hours:1)).toIso8601String()};
    final ai=<String,Object?>{...user,'role':'bound_machine','answer':'白色信封'};
    expect(run([user,ai]).single.text,contains('白色信封'));
    expect(run([user]),isEmpty);
    expect(run([user,{...ai,'round_id':'two'}]),isEmpty);
    expect(run([user,{...ai,'status':'pending'}]),isEmpty);
    expect(run([user,{...ai,'answer':null,'message':'轮到你了'}]),isEmpty);
  });
  test('accepted substitute keeps original criterion and records both sources', () {
    final saved = review([assent, delivery]);
    expect(saved.state, 'completed');
    expect(saved.criterion, wish.criterion);
    expect(saved.evidenceIds, containsAll(['yes', 'photo']));
  });
  test('prior agreement, actual photo and later clarification complete together', () {
    final confirmation = WishEvidence(id:'confirm',kind:'user_text',text:'路边的狗狗就是我们商量的那只',
      at:start.add(const Duration(days:3)));
    final done = WishPolicy.apply(wishes:[wish],evidence:[proposal,assent,delivery,confirmation],
      canGenerate:false,catalogIds:{},now:start.add(const Duration(days:4)),payload:{'updates':[
        {'id':wish.id,'state':'completed','observed':true,'confidence':.97,'same_target':false,
         'evidence_id':confirmation.id,'quote':confirmation.text,
         'agreement':{'proposal_id':proposal.id,'evidence_id':assent.id,'quote':assent.text},
         'supporting_photo':{'evidence_id':delivery.id,'quote':delivery.vision},'confirms_photo_meets_criterion':true}
      ]}).single;
    expect(done.evidenceIds, containsAll(['offer','yes','photo','confirm']));
    expect(done.state,'completed');
  });
  test('R29.7.19 old photo, later identification and same-subject story need all three sources', () {
    final pet = CompanionWish(id:'cat', goal:'想看看你家的猫，再听一件它的糗事',
        reason:'好奇它调皮的样子', route:'user', criterion:'认出家猫并听一件它的糗事',
        completionKind:'user_photo', needsStory:true, createdAt:start, updatedAt:start);
    final prior = WishEvidence(id:'img', kind:'user_photo', text:'橘猫躺在窗台上',
        vision:'橘猫躺在窗台上', at:start.subtract(const Duration(days:3)),
        messageId:'photo', messageRevision:2);
    final clarification = WishEvidence(id:'which', kind:'user_text', text:'之前那张橘猫就是我家猫。',
        at:start.add(const Duration(hours:2)), messageId:'which', messageRevision:0);
    final story = WishEvidence(id:'story', kind:'user_text', text:'昨天它跳进纸箱，结果被自个儿的尾巴吓了一跳。',
        at:start.add(const Duration(hours:3)), messageId:'story', messageRevision:0);
    CompanionWish check({Map delta=const {}, String? omit, CompanionWish? target}) => WishPolicy.apply(
      wishes:[target ?? pet], evidence:[prior,clarification,story].where((e)=>e.id!=omit).toList(),
      canGenerate:false, catalogIds:{}, now:start.add(const Duration(days:1)),
      payload:{'updates':[{
        'id':pet.id, 'state':'completed', 'observed':true, 'confidence':.97, 'same_target':true,
        'evidence_id':clarification.id, 'quote':clarification.text,
        'supporting_photo':{'evidence_id':prior.id,'quote':prior.vision},
        'supporting_text':{'evidence_id':story.id,'quote':story.text},
        'story_matches_photo':true, 'confirms_photo_meets_criterion':true, ...delta,
      }]}).single;
    final done = check();
    expect(done.state, 'completed');
    expect(done.evidenceIds, unorderedEquals(['img','which','story']));
    expect(done.sourceHistory.single['refs'], hasLength(3));
    expect(done.lastEvidenceAt, story.at);
    for (final key in ['img','which','story']) {
      expect(check(omit:key).active, isTrue);
    }
    expect(check(delta:{'story_matches_photo':false}).active, isTrue);
    expect(check(delta:{'confirms_photo_meets_criterion':false}).active, isTrue);
    expect(check(delta:{'supporting_text':{'evidence_id':'which','quote':clarification.text}}).active, isTrue);
    final fresh = CompanionWish.fromJson({...pet.toJson(), 'criterion':'重新拍一张家猫的照片并讲一件糗事'});
    expect(check(target:fresh, delta:{'reason_code':'new_result_required'}).active, isTrue);
  });

  test('bookmarks are private, bounded, durable across pause and cleared on release', () {
    var notes = <WishNote>[];
    for (var i=0;i<10;i++) {
      notes = WishNote.merge(notes,WishNote('proposal',['chat:$i']));
    }
    expect(notes,hasLength(8));
    expect(WishNote.merge(notes,notes.last),same(notes));
    final pending = wish.copyWith(notes:notes,state:'paused');
    expect(CompanionWish.fromJson(pending.toJson()).notes,hasLength(8));
    expect(pending.publicEntry().toString(),isNot(contains('chat:9')));
    expect(pending.copyWith(state:'abandoned').notes,isEmpty);
    expect(pending.copyWith(state:'completed').notes,isEmpty);
    expect(wish.notes,isEmpty);
  });
  test('progress rotation preserves the current delivery and its sent reply across restore', () {
    final delivery = const WishNote('delivery',['chat:mine']);
    final reply = const WishNote(WishNote.companionReply,['chat:mine','chat:hers']);
    final progress = List.generate(12,(i)=>WishNote('progress',['chat:step$i']));
    var w = wish.recordNote(delivery,start);
    for (final n in progress) { w = w.recordNote(n,start); }
    w = CompanionWish.fromJson(w.toJson());
    expect(w.notes,hasLength(8));
    expect(w.outstandingDelivery,'chat:mine');
    w = w.recordNote(reply,start);
    for (final n in progress.reversed) { w = w.recordNote(n,start); }
    w = CompanionWish.fromJson(w.toJson());
    expect(w.notes,hasLength(8));
    expect(w.linksReply('chat:mine','chat:hers'),isTrue);
    expect(w.outstandingDelivery,isNull);
    w = w.recordNote(const WishNote('delivery',['chat:later']),start);
    expect(w.outstandingDelivery,'chat:later');
  });

  test('only the bookmarked event time extends the inactivity window', () {
    final day29 = start.add(const Duration(days:29));
    const note = WishNote('agreement',['chat:u','chat:a']);
    final updated = wish.recordNote(note,day29);
    expect(WishPolicy.age(updated,start.add(const Duration(days:31))).state,'active');
    expect(updated.recordNote(note,day29),same(updated));
    expect(updated.recordNote(const WishNote('proposal',['chat:old']),start).updatedAt,day29);
    expect(WishPolicy.age(updated,start.add(const Duration(days:60))).state,'paused');
    expect(updated.copyWith(state:'paused').recordNote(note,day29).state,'paused');
  });

  test('a promise, missing acceptance or later unrelated acceptance cannot complete', () {
    expect(review([assent]).active, true);
    expect(review([delivery]).active, true);
    expect(review([assent, delivery], observed: false).active, true);
    for (final candidate in [
      WishEvidence(id: 'yes', kind: 'user_text', text: assent.text, at: assent.at),
      WishEvidence(id: 'yes', kind: 'assistant_text', text: '狗也可爱，猫以后再拍吧', at: assent.at),
      WishEvidence(id: 'yes', kind: 'assistant_text', text: assent.text, at: start),
      WishEvidence(id: 'yes', kind: 'assistant_text', text: assent.text, at: start.add(const Duration(days: 3))),
    ]) {
      expect(review([candidate, delivery]).active, true);
    }
  });
  test('agreed film substitution accepts the delivered reflection and keeps the initial wish', () {
    final movie = CompanionWish(id: 'film', goal: '一起聊一部太空科幻片',
      reason: '', route: 'user', criterion: '交流看片时走神的那个片段',
      completionKind: 'user_text', createdAt: start, updatedAt: start);
    final agreement = WishEvidence(id: 'reply', kind: 'assistant_text',
      proposalIds: ['film-offer'], text: '不在太空也行，我们就聊这部。', at: start.add(const Duration(days: 1)));
    final actual = WishEvidence(id: 'seen', kind: 'user_text',
      text: '走廊灯灭的时候，我走神想起以前的家。', at: start.add(const Duration(days: 2)));
    CompanionWish check({required bool observed}) => WishPolicy.apply(
      wishes: [movie], evidence: [WishEvidence(id:'film-offer',kind:'user_text',
        text:'没有太空题材，换这部行吗？',at:start.add(const Duration(hours:12))),agreement, actual], catalogIds: {}, canGenerate: false,
      now: start.add(const Duration(days: 3)), payload: {'updates': [
        {'id': movie.id, 'state': 'completed', 'observed': observed,
         'same_target': false, 'confidence': .95, 'evidence_id': actual.id,
         'quote': actual.text, 'agreement': {'evidence_id': agreement.id, 'quote': agreement.text,'proposal_id':'film-offer'}},
      ]}).single;
    expect(check(observed: false).active, isTrue);
    final done = check(observed: true);
    expect(done.state, 'completed');
    expect(done.criterion, movie.criterion);
    expect(done.evidenceIds, containsAll([agreement.id, actual.id]));
  });

}

