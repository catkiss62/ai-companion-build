"""Protect recovery ownership and preserve manual Stop and reply contracts."""
from pathlib import Path
import re

app = Path(__file__).resolve().parents[1]
read = lambda path: (app / path).read_text()
task = read('lib/core/mcp/cedar_timed_play_task.dart')
for token in ('_reconcileLocked', "'cedar_toy_action_lease_until'", 'onlyIfActive: true',
              'snapshot_clock_rebuilt', 'runtime_clock_rebuilt', 'expectedRaw: raw',
              "session.pauseSource != 'remote_wait_unroutable'", "'game_finished'",
              'period.tick(now, pause: waiting)', "'finished_or_waiting_user'"):
    assert token in task, token
assert 'Timer.periodic' not in task and 'client.play(' not in task
assert "reason = 'runtime_interrupted'" not in task
clock = read('lib/core/mcp/cedar_play_session_policy.dart')
for token in ('checkpointGap = Duration(seconds: 30)', 'observedTaskGap', 'clockId',
              "task?['id'] != state.taskId", 'recorded?.clockId != state.clockId',
              'expectedSettings:', 'processEpoch'):
    assert token in clock, token
engine = read('lib/core/mcp/cedar_toy_autonomy_engine.dart')
assert 'if (period?.taskId.isNotEmpty == true && await playPeriods.load() == null)' not in engine
assert 'if (period?.taskId.isNotEmpty == true)' in engine
assert 'CedarTimedPlayTaskStore(db).reconcile(DateTime.now())' in engine
assert 'if (tick.usedMs >= tick.limitMs)' in engine
assert 'CedarPlaySession.checkpointGap' in read('lib/core/maintenance/recovery_orchestrator.dart')
snapshot = read('lib/core/sync/snapshot_service.dart')
assert snapshot.count("'cedar_toy_play_session_v1': ''") == 2
assert snapshot.count("'cedar_timed_play_task_lease_v1': '0'") == 2
assert 'await CedarPlaySessionStore(db).pause(DateTime.now());' in snapshot
log = read('lib/core/mcp/cedar_play_transition_log.dart')
assert 'entries.length > 32' in log and "'contentIncluded': false" in log
assert 'timedTaskTransitions' in read('lib/core/diagnostics/preflight_diagnostics.dart')
# Manual control now changes the activity, clock, pending registration and
# ended report in one transaction. It must not perform several independent
# runner writes, which could let an old registration restart after Stop.
runner = read('lib/core/agent/agent_tool_runner.dart')
assert 'CedarToyActivityStore(db).applyControl(' in runner
activity = read('lib/core/mcp/cedar_toy_activity.dart')
control = activity.split('Future<LocalEffectAdmission> applyControl(', 1)[1].split('Future<void>', 1)[0]
for token in ('handle.transaction', 'fence.matches(txn)',
              'originalUserControlRevisionInTransaction',
              'CedarTimedPlayTaskStore.cancelPendingInTransaction(txn,',
              'CedarTimedPlayTaskStore.finishInTransaction(txn,',
              'requireTurnNotCancelled(isCancelled)', 'userControlRevisionKey: _uuid.v4()'):
    assert token in control, token
assert 'userControlRevision' in task and "'cancelledReason'" in task
assert "await CedarPlaySessionStore(db).end('user_pause')" in clock
assert 'CedarPlayTransitionLog' not in read('lib/core/desire/proactive_engine.dart')
assert re.search(r'^version: 0.42.(?:61\+305|62\+306|63\+307|64\+308|65\+309|66\+310|67\+311|68\+312|69\+313|70\+314|71\+315|72\+316|73\+317|74\+318|75\+319|76\+320|77\+321|78\+322|79\+323|80\+324|81\+325|82\+326|83\+327|84\+328|85\+329|86\+330|87\+331|88\+332|89\+333|90\+334|91\+335|92\+336|93\+337|94\+338|95\+339|96\+340|97\+341|98\+342|99\+343|100\+344|101\+345|102\+346|103\+347|104\+348|105\+349|106\+350|107\+351|108\+352|109\+353|110\+354|111\+355|112\+356|113\+357|114\+358|115\+359|116\+360|117\+361|118\+362|119\+363|120\+364|121\+365|122\+366|123\+367|124\+368|125\+369|126\+370|127\+371|128\+372|129\+373|130\+374|131\+375|132\+376|133\+377|134\+378|135\+379|136\+380|137\+381|138\+382|139\+383|140\+384|141\+385|142\+386|143\+387|144\+388|145\+389|146\+390|147\+391|148\+392|149\+393|(?:150\+394|151\+395|152\+396|(?:153\+397|154\+398|155\+399|156\+400|157\+401|158\+402|159\+403|160\+404|161\+405|162\+406|163\+407|164\+408|(?:165\+409|(?:166\+410|(?:167\+411|(?:168\+412|(?:169\+413|(?:170\+414|(?:171\+415|(?:172\+416|(?:173\+417|174\+418|175\+419|176\+420|177\+421|178\+422|179\+423|180\+424|181\+425|182\+426|183\+427|184\+428|185\+429|186\+430|187\+431|(?:188\+432|189\+433|190\+434|191\+435|192\+436|193\+437|194\+438|195\+439|196\+440|197\+441|198\+442|199\+443|200\+444|201\+445|202\+446|203\+447|204\+448|205\+449|206\+450|207\+451|208\+452|209\+453|210\+454|211\+455|212\+456|213\+457|214\+458|215\+459|216\+460|217\+461|218\+462|219\+463|220\+464|221\+465|222\+466|223\+467|224\+468|225\+469|226\+470|227\+471|228\+472|229\+473|230\+474|231\+475|232\+476|233\+477|234\+478|235\+479|236\+480|237\+481|238\+482|239\+483|240\+484|241\+485|242\+486|243\+487|244\+488|245\+489|246\+490|247\+491|248\+492|249\+493|250\+494|251\+495|252\+496|253\+497|254\+498|255\+499|256\+500|257\+501|258\+502|259\+503|260\+504|261\+505|262\+506|263\+507|264\+508|265\+509|266\+510|267\+511|268\+512|269\+513|270\+514|271\+515|272\+516|273\+517|274\+518|275\+519|276\+520|277\+521|278\+522|279\+523|280\+524|281\+525|282\+526|283\+527|284\+528|285\+529|286\+530|287\+531|288\+532|289\+533|290\+534|291\+535|292\+536|293\+537|294\+538|295\+539|296\+540|297\+541|298\+542|299\+543|300\+544|301\+545|302\+546|303\+547|304\+548|305\+549|306\+550|307\+551|308\+552|309\+553|310\+554|311\+555|312\+556|313\+557|314\+558|315\+559|316\+560|317\+561|318\+562|319\+563|320\+564|321\+565|322\+566|323\+567|324\+568|325\+569|326\+570|327\+571|328\+572|329\+573|330\+574|331\+575|332\+576|333\+577|334\+578|335\+579|336\+580|337\+581|338\+582|339\+583|340\+584|341\+585|342\+586|343\+587|344\+588|345\+589|346\+590|347\+591|348\+592|349\+593|350\+594|351\+595|352\+596|353\+597|354\+598|355\+599|356\+600|357\+601|358\+602|359\+603|360\+604|361\+605|362\+606|363\+607|364\+608|365\+609|366\+610|367\+611|368\+612|369\+613|370\+614|371\+615|372\+616|373\+617|374\+618|375\+619|376\+620|377\+621|378\+622|379\+623|380\+624|381\+625|382\+626|383\+627|384\+628|385\+629|386\+630|387\+631|388\+632|389\+633|390\+634|391\+635|392\+636|393\+637|394\+638|395\+639|396\+640)))))))))))))$', read('pubspec.yaml'), re.M)
assert (app / 'test/cedar_timed_recovery_v04261_test.dart').is_file()
print('v0.42.61 timed recovery, task clock, writer fencing and neutral manual Stop wired')
