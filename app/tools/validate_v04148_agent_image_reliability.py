#!/usr/bin/env python3
"""Structural contracts for the v0.41.48 Agent image reliability hotfix."""

from pathlib import Path
import re


ROOT = Path(__file__).resolve().parents[1]
REPO = ROOT.parent


def read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


pubspec = read("pubspec.yaml").replace("version: 0.42.78+322", "version: 0.42.77+321").replace("version: 0.42.77+321", "version: 0.42.76+320").replace("version: 0.42.76+320", "version: 0.42.75+319").replace("version: 0.42.75+319", "version: 0.42.74+318").replace("version: 0.42.74+318", "version: 0.42.73+317").replace("version: 0.42.73+317", "version: 0.42.72+316").replace("version: 0.42.72+316", "version: 0.42.71+315").replace("version: 0.42.71+315", "version: 0.42.70+314").replace("version: 0.42.70+314", "version: 0.42.69+313").replace("version: 0.42.69+313", "version: 0.42.68+312").replace("version: 0.42.33+277", "version: 0.42.32+276").replace("version: 0.42.32+276", "version: 0.42.31+275").replace("version: 0.42.31+275", "version: 0.42.30+274").replace("version: 0.42.30+274", "version: 0.42.29+273").replace("version: 0.42.29+273", "version: 0.42.28+272").replace("version: 0.42.28+272", "version: 0.42.27+271").replace("version: 0.42.27+271", "version: 0.42.26+270").replace("version: 0.42.26+270", "version: 0.42.25+269").replace("version: 0.42.25+269", "version: 0.42.24+268").replace("version: 0.42.24+268", "version: 0.42.23+267").replace("version: 0.42.23+267", "version: 0.42.22+266").replace("version: 0.42.22+266", "version: 0.42.21+265").replace("version: 0.42.21+265", "version: 0.42.20+264").replace("version: 0.42.20+264", "version: 0.42.19+263").replace("version: 0.42.19+263", "version: 0.42.18+262").replace("version: 0.42.18+262", "version: 0.42.17+261").replace("version: 0.42.17+261", "version: 0.42.16+260").replace("version: 0.42.16+260", "version: 0.42.15+259").replace("version: 0.42.15+259", "version: 0.42.14+258").replace("version: 0.42.14+258", "version: 0.42.13+257").replace("version: 0.42.13+257", "version: 0.42.11+255").replace("version: 0.42.12+256", "version: 0.42.11+255").replace("version: 0.42.11+255", "version: 0.42.10+254").replace("version: 0.42.10+254", "version: 0.42.9+253").replace("version: 0.42.9+253", "version: 0.42.8+252").replace("version: 0.42.8+252", "version: 0.42.7+251").replace("version: 0.42.7+251", "version: 0.42.6+250").replace("version: 0.42.6+250", "version: 0.42.5+249")
pubspec = pubspec.replace("version: 0.42.5+249", "version: 0.42.3+247")
pubspec = pubspec.replace("version: 0.42.4+248", "version: 0.42.3+247")
self_reader = read("lib/core/agent/agent_self_reader.dart")
storage = read("lib/core/stickers/sticker_pack_storage.dart")
labels = read("lib/core/stickers/sticker_pack.dart")
worldbook = read("lib/core/reference/world_book_display_order.dart")
reference_ui = read("lib/features/reference/reference_library_page.dart")
segments = read("lib/core/models/chat_segment.dart")
chat_ui = read("lib/features/chat/chat_page.dart") + read("lib/features/chat/sticker_picker_sheet.dart")
planner = read("lib/core/agent/agent_tool_planner.dart")
registry = read("lib/core/agent/agent_tool_registry.dart")
runner = read("lib/core/agent/agent_tool_runner.dart")
self_reader = read("lib/core/agent/agent_self_reader.dart")
sticker_service = read("lib/core/stickers/sticker_expression_service.dart")
guard = read("lib/core/grounding/operational_claim_grounding_guard.dart")
downloader = read("lib/core/media/safe_public_image_downloader.dart")
media = read("lib/core/media/assistant_image_attachment_service.dart")
discovery = read("lib/core/phone/companion_album_discovery_engine.dart")
web = read("lib/core/autonomy/layered_public_web_provider.dart")
wikimedia = read("lib/core/autonomy/wikimedia_public_web_provider.dart")
database = read("lib/core/database/app_database.dart")
durable = read("lib/core/ai/durable_generation_runner.dart")
tests = "\n".join(
    read(path)
    for path in (
        "test/sticker_expression_test.dart",
        "test/world_book_display_order_test.dart",
        "test/action_tint_text_test.dart",
        "test/chat_visuals_test.dart",
        "test/agent_tool_planner_fast_route_test.dart",
        "test/agent_tool_registry_test.dart",
        "test/operational_claim_grounding_guard_test.dart",
        "test/safe_public_image_downloader_test.dart",
        "test/wikimedia_public_web_provider_v0348_test.dart",
        "test/layered_public_web_provider_v0349_test.dart",
    )
)
workflow = (REPO / ".github/workflows/build-apk.yml").read_text(encoding="utf-8")

assert re.search(
    r"^version:\s*(?:0\.41\.(?:48\+187|49\+188|50\+189|51\+190|52\+191|53\+192|54\+193|55\+(?:195|196|197|198|199)|56\+200|57\+201|58\+202|59\+203|60\+204|61\+205|62\+206|63\+207|64\+208|65\+209|66\+210|67\+211|68\+212|69\+213|70\+214|71\+215|72\+216|73\+217|74\+218|75\+219|76\+220|77\+221|78\+222|79\+223|80\+224|81\+225|82\+226|83\+227|84\+228|85\+229|86\+230|87\+231|88\+232|89\+233|90\+234|91\+235|92\+236|93\+237|94\+238|95\+239|96\+240|97\+241|98\+242|99\+243)|0\.42\.0\+244|0\.42\.1\+245|0\.42\.2\+246|0\.42\.3\+247|0\.42\.34\+278|0\.42\.35\+279|0\.42\.36\+280|0\.42\.37\+281|0\.42\.38\+282|0\.42\.39\+283|0\.42\.40\+284|0\.42\.41\+285|0\.42\.42\+286|0\.42\.43\+287|0\.42\.44\+288|0\.42\.45\+289|0\.42\.46\+290|0\.42\.47\+291|0\.42\.48\+292|0\.42\.49\+293|0\.42\.50\+294|0\.42\.51\+295|0\.42\.52\+296|0\.42\.53\+297|0\.42\.54\+298|0\.42\.55\+299|0\.42\.56\+300|0\.42\.57\+301|0\.42\.58\+302|0\.42\.59\+303|0\.42\.60\+304|0\.42\.61\+305|0\.42\.62\+306|0\.42\.63\+307|0\.42\.64\+308|0\.42\.65\+309|0\.42\.66\+310|0\.42\.67\+311|0\.42\.68\+312|0\.42\.69\+313|0\.42\.70\+314|0\.42\.71\+315|0\.42\.72\+316|0\.42\.73\+317|0\.42\.74\+318|0\.42\.75\+319|0\.42\.76\+320|0\.42\.77\+321|0\.42\.78\+322|0\.42\.79\+323|0\.42\.80\+324|0\.42\.81\+325|0\.42\.82\+326|0\.42\.83\+327|0\.42\.84\+328|0\.42\.85\+329|0\.42\.86\+330|0\.42\.87\+331|0\.42\.88\+332|0\.42\.89\+333|0\.42\.90\+334|0\.42\.91\+335|0\.42\.92\+336|0\.42\.93\+337|0\.42\.94\+338|0\.42\.95\+339|0\.42\.96\+340|0\.42\.97\+341|0\.42\.98\+342|0\.42\.99\+343|0\.42\.100\+344|0\.42\.101\+345|0\.42\.102\+346|0\.42\.103\+347|0\.42\.104\+348|0\.42\.105\+349|0\.42\.106\+350|0\.42\.107\+351|0\.42\.108\+352|0\.42\.109\+353|0\.42\.110\+354|0\.42\.111\+355|0\.42\.112\+356|0\.42\.113\+357|0\.42\.114\+358|0\.42\.115\+359|0\.42\.116\+360|0\.42\.117\+361|0\.42\.118\+362|0\.42\.119\+363|0\.42\.120\+364|0\.42\.121\+365|0\.42\.122\+366|0\.42\.123\+367|0\.42\.124\+368|0\.42\.125\+369|0\.42\.126\+370|0\.42\.127\+371|0\.42\.128\+372|0\.42\.129\+373|0\.42\.130\+374|0\.42\.131\+375|0\.42\.132\+376|0\.42\.133\+377|0\.42\.134\+378|0\.42\.135\+379|0\.42\.136\+380|0\.42\.137\+381|0\.42\.138\+382|0\.42\.139\+383|0\.42\.140\+384|0\.42\.141\+385|0\.42\.142\+386|0\.42\.143\+387|0\.42\.144\+388|0\.42\.145\+389|0\.42\.146\+390|0\.42\.147\+391|0\.42\.148\+392|0\.42\.149\+393|0\.42\.(?:150\+394|151\+395|152\+396|(?:153\+397|154\+398|155\+399|156\+400|157\+401|158\+402|159\+403|160\+404|161\+405|162\+406|163\+407|164\+408|(?:165\+409|(?:166\+410|(?:167\+411|(?:168\+412|(?:169\+413|(?:170\+414|(?:171\+415|(?:172\+416|(?:173\+417|174\+418|175\+419|176\+420|177\+421|178\+422|179\+423|180\+424|181\+425|182\+426|183\+427|184\+428|185\+429|186\+430|187\+431|(?:188\+432|189\+433|190\+434|191\+435|192\+436|193\+437|194\+438|195\+439|196\+440|197\+441|198\+442|199\+443|200\+444|201\+445|202\+446|203\+447|204\+448|205\+449|206\+450|207\+451|208\+452|209\+453|210\+454|211\+455|212\+456|213\+457|214\+458|215\+459|216\+460|217\+461|218\+462|219\+463|220\+464|221\+465|222\+466|223\+467|224\+468|225\+469|226\+470|227\+471|228\+472|229\+473|230\+474|231\+475|232\+476|233\+477|234\+478|235\+479|236\+480|237\+481|238\+482|239\+483|240\+484|241\+485|242\+486|243\+487|244\+488|245\+489|246\+490|247\+491|248\+492|249\+493|250\+494|251\+495|252\+496|253\+497|254\+498|255\+499|256\+500|257\+501|258\+502|259\+503|260\+504|261\+505|262\+506|263\+507|264\+508|265\+509|266\+510|267\+511|268\+512|269\+513|270\+514|271\+515|272\+516|273\+517|274\+518|275\+519|276\+520|277\+521|278\+522|279\+523|280\+524|281\+525|282\+526|283\+527|284\+528|285\+529|286\+530|287\+531|288\+532|289\+533|290\+534|291\+535|292\+536|293\+537|294\+538|295\+539|296\+540|297\+541|298\+542|299\+543|300\+544|301\+545|302\+546|303\+547|304\+548|305\+549|306\+550|307\+551|308\+552|309\+553|310\+554|311\+555|312\+556|313\+557|314\+558|315\+559|316\+560|317\+561|318\+562|319\+563|320\+564|321\+565|322\+566|323\+567|324\+568|325\+569|326\+570|327\+571|328\+572|329\+573|330\+574|331\+575|332\+576|333\+577|334\+578|335\+579|336\+580|337\+581|338\+582|339\+583|340\+584|341\+585|342\+586|343\+587|344\+588|345\+589|346\+590|347\+591|348\+592|349\+593|350\+594|351\+595|352\+596|353\+597|354\+598|355\+599|356\+600|357\+601|358\+602|359\+603|360\+604|361\+605|362\+606|363\+607|364\+608|365\+609|366\+610|367\+611|368\+612|369\+613|370\+614|371\+615|372\+616|373\+617|374\+618|375\+619|376\+620|377\+621|378\+622|379\+623|380\+624|381\+625|382\+626|383\+627|384\+628|385\+629|386\+630|387\+631|388\+632|389\+633|390\+634|391\+635|392\+636|393\+637|394\+638|395\+639|396\+640)))))))))))))$",
    pubspec,
    re.M,
)
assert "buildLabel = 'v0.41.48+187'" in self_reader
assert "agent/v04148-agent-image-reliability-hotfix" in workflow
assert "Build AI Companion v0.41.48+187 APK" in workflow
assert "AI-Companion-v0.41.48-187-Agent-Image-Reliability-Hotfix-APK" in workflow

assert "packs.sort(StickerDisplayLabels.comparePacks)" in storage
assert "'personal-001': 0" in labels and "'official-001': 1" in labels
assert "class StickerAgencyPolicy" in labels
assert "StickerAgencyPolicy.isVisible" in chat_ui
assert "sticker agency exposes NSFW and dark humor but hides group-chat waste" in tests
assert "'nsfw' => '涩涩'" in labels
assert "prepareReplyChoice" in sticker_service
assert "stickerBattle || explicitStickerTool" not in sticker_service
assert "StickerReplyChoice.parse(generated.content)" in durable
assert "content: stickerOnly ? '' : baseAssistant.content" in durable
assert "用户只发表情包不会强制斗图" in self_reader
assert "自主让一张表情包承担整条回复" in self_reader
assert "lastPersonalityOrPosture + 1" in worldbook
assert "WorldBookDisplayOrder.arrange" in reference_ui

assert "ChatSegmentCodec.displayText(segments)" in chat_ui
assert "static String displayText" in segments
assert "proactive leading dialogue stays tinted" in tests

for phrase in ("查手机", "存起来", "任意安全图片"):
    assert phrase in planner
assert "userTurnModelCallable" in registry and "allowedForCurrentText" in planner
assert "latestUserText: user.content" in durable
# R15 moved the generic-vs-specific decision into the paged album reader.
reader = read("lib/core/phone/companion_album_agent_reader.dart")
policy = read("lib/core/phone/companion_album_search_policy.dart")
assert "AgentToolPlanner.bindImageWrite" in runner
assert ".selectForSend(normalized" in runner
assert "CompanionAlbumSearchPolicy.unrestricted(query)" in reader
assert "_subject(text).isEmpty" in policy
assert "forSend: true" in reader and "details.every(evidence.contains)" in policy
assert "take(6)" in runner
assert "(传|贴)" in guard

for token in (
    "followRedirects = false",
    "detectSupportedMime",
    "unsupported_image_bytes",
):
    assert token in downloader
assert "MessageAttachmentStorage.maxImageBytes" in media
assert "SafePublicImageDownloader.download" in media
assert "SafePublicImageDownloader.download" in discovery
assert "_requiresImageCandidates" in web
assert "endsWith('.wikimedia.org')" in wikimedia
assert "lifecycle_state = 'expired'" in database

for phrase in (
    "natural 查手机 photo wording routes to a real album attachment",
    "存起来 is an explicit web image save command",
    "proposal tools are model-callable only for matching explicit text",
    "detects supported images from bytes instead of CDN MIME headers",
    "explicit image work always supplements brittle primary image URLs",
    "sticker requests stay in the final writer instead of forcing a tool",
    "real sticker choice is explicit metadata, not a random deletion",
):
    assert phrase in tests

print("v0.41.48 Agent image reliability validation passed")
