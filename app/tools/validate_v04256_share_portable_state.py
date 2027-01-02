"""Wiring/inventory guard; behavioral roundtrip, rollback and motion tests run in CI."""
from pathlib import Path
import re
app=Path(__file__).resolve().parents[1]
read=lambda path:(app/path).read_text()
activity=read('lib/core/mcp/cedar_toy_activity.dart')
assert "leisure('every5', '5轮回复', 5)" in activity
assert "fast('every1', '1轮回复', 1)" in activity
assert "spectate('every10', '10轮回复', 10)" in activity
assert 'soloStepGap => const Duration(minutes: 2)' in activity
assert re.search(r'completedPlayRounds:\s*state\.completedPlayRounds\s*\+', activity)
assert 'CedarSoloEpisodePolicy.isStateChangingAction(action)' in activity
share=read('lib/core/mcp/cedar_live_share_policy.dart')
assert '.take(6)' not in share
for token in ('intervalElapsed', 'noteDelivered', 'refreshPending', 'isResultReport',
              'sharedThrough', 'deliveredRound', 'shareRounds'):
    assert token in share,token
assert 'completeJson(' not in share and 'streamChat(' not in share
engine=read('lib/core/mcp/cedar_toy_autonomy_engine.dart')
assert re.search(r'CedarLiveSharePolicy\(db\)\s*\.offer\(updated,', engine)
assert '真实推进了一步。${updated.lastOutcome}' not in engine
proactive=read('lib/core/desire/proactive_engine.dart')
assert proactive.count('.deliveryAllowed(')>=3
commit=proactive.index('final commitBlock = await db.commitProactiveMessageIfCurrent')
assert proactive.index('await CedarLiveSharePolicy(db).noteDelivered(',commit)>commit
assert 'messageId: message.id' in proactive
ui=read('lib/features/chat/cedar_toy_activity_window.dart')
assert 'Row(' in ui and 'Expanded(' in ui and 'width: double.infinity' in ui
chat=read('lib/features/chat/chat_page.dart')
assert chat.index("title: '记住事项'")<chat.index("title: '代办提醒'")
assert 'const RememberedUserFactsPage()' in chat
snapshot=read('lib/core/sync/snapshot_service.dart')
# Default and takeover exports remain self-contained. Reject a mismatched
# index or a v8 transfer before resolving any files on this installation.
for token in ('exportBackupBundle({bool lightweight = false})',
              'final previews = lightweight && !isTakeover',
              'final protocol = songs.sizes.isNotEmpty ? 9 : (previews.isEmpty ? 7 : 8);',
              "'protocol_version': protocol,", 'protocolVersion: protocol,',
              'protocolVersion < 1 || protocolVersion > 9',
              'if (protocolVersion == 9)', 'SongSnapshot.checkedName(name, size)',
              'archiveKind != SnapshotArchiveKind.backup || recordings.isEmpty',
              'await songs.validate(backup, manifest, recordings, target, _archiveLimits)',
              'backup.containsKey(SongSnapshot.indexKey)',
              '(protocolVersion == 8) != backup.containsKey(GeneratedImageSnapshot.indexKey)',
              'protocolVersion == 8 && archiveKind != SnapshotArchiveKind.backup',
              'GeneratedImageSnapshot.validate(backup)', '_validateMediaReferences(backup, hashes)',
              'portableStorage.exportTo', 'PortableCompanionStorage.validatePayload',
              'portableStorage.prepare', '_restoreCoordinator.install('):
    assert token in snapshot,token
coordinator=read('lib/core/sync/snapshot_restore_coordinator.dart')
assert 'await portable?.rollback()' in coordinator
assert 'await portable?.commit()' in coordinator
storage=read('lib/core/storage/portable_companion_storage.dart')
for token in ('followLinks: false', 'entity is Link', 'safePath', 'sha256.bind',
              'PreparedDirectorySwap.prepare', 'validateSnapshotDirectory',
              'native.finish(snapshot, commit: false)'):
    assert token in storage,token
assert re.search(r'replacePortableSettings\(\s*previousConfig!', storage)
secure=read('lib/core/storage/secure_config.dart')
allow=secure.split('static const portableKeys',1)[1].split('};',1)[0]
for secret in ('_apiKeyName','_cedarToyTokenName','_openRouterApiKeyName','_weatherApiKeyName',
               '_visionApiKeyName','_agnesApiKeyName','_tavilyApiKeyName','_aiWangYouApiKeyName'):
    assert secret not in allow,secret
assert '_storage.readAll(' not in secure
# Every durable user table remains covered. The seven exceptions are transient
# migration/runtime/diagnostic tables and must never confer device ownership.
database=read('lib/core/database/app_database.dart')
created=set(re.findall(r'CREATE TABLE(?: IF NOT EXISTS)? (\w+)',database))
export=database.split('Future<Map<String, Object?>> exportAll()',1)[1].split('// Read the whole',1)[0]
exported=set(re.findall(r"'([a-z_]+)'",export.split('const tables',1)[1]))
assert created-exported=={'maintenance_runs','memory_retrieval_audit','messages_v20',
                         'proactive_policy_events','provider_health_events','transfer_receipts',
                         'pending_media_owners'}
pat=read('android/app/src/main/java/com/catkiss/senlive2dcompanion/CaicaiHeadPat.java')
assert 'EASTER_EGG_SECONDS = 2.8f' in pat and 'age < EASTER_EGG_SECONDS) return false' in pat
host=read('android/app/src/main/kotlin/com/catkiss/senlive2dcompanion/CaicaiPlatformView.kt')
assert 'if(!inside && !patTriggered)' in host
rate=read('android/app/src/main/java/com/catkiss/senlive2dcompanion/CaicaiRootTiltSmoother.java')
assert 'DEFAULT_MAX_DEGREES_PER_SECOND = 25f' in rate
assert 'Math.min(.05f, deltaSeconds)' in rate
model=read('android/app/src/main/java/com/catkiss/senlive2dcompanion/SenLive2DModel.java')
assert model.count('rootTiltSmoother.update(rootTilt, frameDelta)')==2
for test in ('cedar_share_rounds_v04256_test.dart','portable_snapshot_v04256_test.dart'):
    assert (app/'test'/test).is_file()
assert (app/'tools/caicai_smoke/src/androidTest/java/com/catkiss/senlive2dcompanion/CaicaiInteractionCadenceSmokeTest.java').is_file()
assert re.search(r'^version: 0.42.(?:56\+300|57\+301|58\+302|59\+303|60\+304|61\+305|62\+306|63\+307|64\+308|65\+309|66\+310|67\+311|68\+312|69\+313|70\+314|71\+315|72\+316|73\+317|74\+318|75\+319|76\+320|77\+321|78\+322|79\+323|80\+324|81\+325|82\+326|83\+327|84\+328|85\+329|86\+330|87\+331|88\+332|89\+333|90\+334|91\+335|92\+336|93\+337|94\+338|95\+339|96\+340|97\+341|98\+342|99\+343|100\+344|101\+345|102\+346|103\+347|104\+348|105\+349|106\+350|107\+351|108\+352|109\+353|110\+354|111\+355|112\+356|113\+357|114\+358|115\+359|116\+360|117\+361|118\+362|119\+363|120\+364|121\+365|122\+366|123\+367|124\+368|125\+369|126\+370|127\+371|128\+372|129\+373|130\+374|131\+375|132\+376|133\+377|134\+378|135\+379|136\+380|137\+381|138\+382|139\+383|140\+384|141\+385|142\+386|143\+387|144\+388|145\+389|146\+390|147\+391|148\+392|149\+393|(?:150\+394|151\+395|152\+396|(?:153\+397|154\+398|155\+399|156\+400|157\+401|158\+402|159\+403|160\+404|161\+405|162\+406|163\+407|164\+408|(?:165\+409|(?:166\+410|(?:167\+411|(?:168\+412|(?:169\+413|(?:170\+414|(?:171\+415|(?:172\+416|(?:173\+417|174\+418|175\+419|176\+420|177\+421|178\+422|179\+423|180\+424|181\+425|182\+426|183\+427|184\+428|185\+429|186\+430|187\+431|(?:188\+432|189\+433|190\+434|191\+435|192\+436|193\+437|194\+438|195\+439|196\+440|197\+441|198\+442|199\+443|200\+444|201\+445|202\+446|203\+447|204\+448|205\+449|206\+450|207\+451|208\+452|209\+453|210\+454|211\+455|212\+456|213\+457|214\+458|215\+459|216\+460|217\+461|218\+462|219\+463|220\+464|221\+465|222\+466|223\+467|224\+468|225\+469|226\+470|227\+471|228\+472|229\+473|230\+474|231\+475|232\+476|233\+477|234\+478|235\+479|236\+480|237\+481|238\+482|239\+483|240\+484|241\+485|242\+486|243\+487|244\+488|245\+489|246\+490|247\+491|248\+492|249\+493|250\+494|251\+495|252\+496|253\+497|254\+498|255\+499|256\+500|257\+501|258\+502|259\+503|260\+504|261\+505|262\+506|263\+507|264\+508|265\+509|266\+510|267\+511|268\+512|269\+513|270\+514|271\+515|272\+516|273\+517|274\+518|275\+519|276\+520|277\+521|278\+522|279\+523|280\+524|281\+525|282\+526|283\+527|284\+528|285\+529|286\+530|287\+531|288\+532|289\+533|290\+534|291\+535|292\+536|293\+537|294\+538|295\+539|296\+540|297\+541|298\+542|299\+543|300\+544|301\+545|302\+546|303\+547|304\+548|305\+549|306\+550|307\+551|308\+552|309\+553|310\+554|311\+555|312\+556|313\+557|314\+558|315\+559|316\+560|317\+561|318\+562|319\+563|320\+564|321\+565|322\+566|323\+567|324\+568|325\+569|326\+570|327\+571|328\+572|329\+573|330\+574|331\+575|332\+576|333\+577|334\+578|335\+579|336\+580|337\+581|338\+582|339\+583|340\+584|341\+585|342\+586|343\+587|344\+588|345\+589|346\+590|347\+591|348\+592|349\+593|350\+594|351\+595|352\+596|353\+597|354\+598|355\+599|356\+600|357\+601|358\+602|359\+603|360\+604|361\+605|362\+606|363\+607|364\+608|365\+609|366\+610|367\+611|368\+612|369\+613|370\+614|371\+615|372\+616|373\+617|374\+618|375\+619|376\+620|377\+621|378\+622|379\+623|380\+624|381\+625|382\+626|383\+627|384\+628|385\+629|386\+630|387\+631|388\+632|389\+633|390\+634|391\+635|392\+636|393\+637|394\+638|395\+639|396\+640)))))))))))))$',read('pubspec.yaml'),re.M)
print('v0.42.56 rounds, lower-leg tilt, held pat, sidebar and v7/v8 portable inventory wired')
