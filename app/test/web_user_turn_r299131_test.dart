import 'dart:convert';

import 'package:ai_companion_localfirst/core/agent/agent_tool.dart';
import 'package:ai_companion_localfirst/core/agent/agent_tool_runner.dart';
import 'package:ai_companion_localfirst/core/agent/read_instruction.dart';
import 'package:ai_companion_localfirst/core/autonomy/layered_public_web_provider.dart';
import 'package:ai_companion_localfirst/core/database/app_database.dart';
import 'package:ai_companion_localfirst/core/diagnostics/web_trace.dart';
import 'package:ai_companion_localfirst/core/platform/android_bridge.dart';
import 'package:ai_companion_localfirst/core/storage/secure_config.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late AppDatabase db;
  late AgentToolRunner runner;
  late SecureConfig config;
  final calls = <http.Request>[];
  const a = 'https://news.example.org/a';
  const b = 'https://news.example.org/b';
  final articles = {
    a: '资料甲。报名资格限已注册用户，有效期到五月底。' * 8,
    b: '资料乙。六月新规。本次活动延期，特别通行证不适用。' * 8,
  };
  var searchStatus = 200, readStatus = 200;
  var empty = false, partial = false;
  http.Response ok(Map value) =>
      http.Response.bytes(utf8.encode(jsonEncode(value)), 200);
  Future<AgentToolResult> run({
    String owner = '帮我查报名',
    String? url,
    String scope = 'user1',
  }) async {
    final result = await runner.runPlan(
      AgentToolPlan(
        calls: [
          AgentToolCall(
            toolId: url == null ? 'public_web.search' : 'public_web.read',
            arguments: url == null
                ? {'query': '活动报名'}
                : {'url': url, 'part': '1'},
            reasonTag: 'explicit_request',
          ),
        ],
      ),
      eventScopeId: scope,
      latestUserText: owner,
      callIndexOffset: calls.length,
    );
    return result.single;
  }

  setUp(() async {
    calls.clear();
    searchStatus = readStatus = 200;
    empty = partial = false;
    db = await AppDatabase.createForTesting(databaseFactoryFfi);
    FlutterSecureStorage.setMockInitialValues({});
    config = SecureConfig.forTesting(const FlutterSecureStorage());
    await config.writeTavilyApiKey('fixture-tavily');
    await config.writeAgnesApiKey('fixture-agnes');
    runner = AgentToolRunner(
      db: db,
      android: AndroidBridge.instance,
      secureConfig: config,
      webClientFactory: () => MockClient((req) async {
        calls.add(req);
        if (req.url.path == '/search') {
          if (searchStatus != 200)
            return http.Response('secret from provider', searchStatus);
          return ok({
            'results': [
              if (!empty)
                for (final url in articles.keys)
                  {'title': '活动资料', 'url': url, 'content': '不可靠的搜索片段'},
            ],
          });
        }
        if (req.url.path == '/extract') {
          if (readStatus != 200)
            return http.Response('secret from provider', readStatus);
          return ok({
            'results': [
              for (final entry in articles.entries)
                if (entry.key != b || !partial)
                  {'url': entry.key, 'raw_content': entry.value},
            ],
          });
        }
        return http.Response('unexpected call', 500);
      }),
    );
  });
  tearDown(() => db.closeForTesting());
  test(
    'two originals go to the writer and browser without a model request or autonomous record',
    () async {
      final result = await run();
      expect(result.succeeded, isTrue, reason: result.promptData);
      expect(result.webEvidence, hasLength(2));
      for (final item in articles.entries) {
        expect(result.promptData, contains(item.key));
        expect(result.promptData, contains(item.value));
      }
      expect(result.promptData, isNot(contains('不可靠的搜索片段')));
      expect(calls.map((r) => r.url.path), ['/search', '/extract']);
      final sql = await db.database;
      final rows = await sql.query('companion_browser_visits');
      expect(rows, hasLength(2));
      expect(rows.map((r) => r['origin']), everyElement('user_turn'));
      expect(rows.map((r) => r['semantic_state']), everyElement('unappraised'));
      expect(await sql.query('public_web_candidates'), isEmpty);
      final next = await run(url: '$a#fees');
      expect(next.succeeded, isTrue, reason: next.promptData);
      expect(next.webEvidence.single.part, 1);
      expect(calls, hasLength(2));
      expect(await sql.query('companion_browser_visits'), hasLength(2));
      runner.clearWebAttempt('user1');
      expect((await run(url: a)).status, AgentToolStatus.blocked);
    },
  );
  test(
    'summary, no-network, quoted instructions and source limits survive tool rewrites',
    () async {
      expect((await run(owner: '别联网')).status, AgentToolStatus.blocked);
      expect((await run(owner: '不要外发，查查报名')).status, AgentToolStatus.blocked);
      expect((await run(owner: '只用百度查报名')).status, AgentToolStatus.blocked);
      expect(
        (await run(owner: '只用百度 $a', url: a)).status,
        AgentToolStatus.blocked,
      );
      expect(ReadInstruction('只用 M Plan').noOfficialWebRecovery, isTrue);
      expect(calls, isEmpty);
      expect(ReadInstruction('他发了「只看摘要」').webSummaryOnly, isFalse);
      expect(ReadInstruction('对谈只看摘要，网页可以读').webSummaryOnly, isFalse);
      final lead = await run(owner: '查报名，只看搜索摘要');
      expect(lead.promptData, contains('不可靠的搜索片段'));
      expect(lead.webEvidence, isEmpty);
      expect(
        (await run(owner: '只看摘要 $a', url: a)).status,
        AgentToolStatus.blocked,
      );
      expect(calls.map((r) => r.url.path), ['/search']);
      final restricted = await run(owner: '只查B站的报名公告');
      expect(
        jsonDecode(calls.last.body)['include_domains'],
        contains('bilibili.com'),
      );
      expect(restricted.succeeded, isFalse);
      expect(
        (await run(owner: '只查B站 $a', url: a)).status,
        AgentToolStatus.blocked,
      );
      expect(calls, hasLength(2));
      expect(
        await (await db.database).query('companion_browser_visits'),
        isEmpty,
      );
    },
  );
  test(
    'normal absence does not turn red, failed extraction preserves leads and reveals no error body',
    () async {
      empty = true;
      final miss = await run();
      expect(miss.status, AgentToolStatus.noResult);
      expect(miss.displayText, isNot(contains('联网异常')));
      empty = false;
      readStatus = 503;
      final failed = await run();
      expect(failed.status, AgentToolStatus.failed);
      expect(failed.displayText, contains('Tavily读取失败 (503)'));
      expect(failed.promptData, contains('仅搜索线索'));
      expect(failed.webEvidence, isEmpty);
      final recorded = await WebTrace.recent(db);
      expect(recorded.first['delivered'], 0);
      final safe = jsonEncode(recorded);
      expect(safe, contains('server_http'));
      for (final raw in [
        'secret',
        'fixture',
        '活动报名',
        '不可靠的搜索片段',
        'example.org',
      ]) {
        expect(safe, isNot(contains(raw)));
      }
      expect(await WebTrace.latestWarning(db), contains('读取失败'));
      expect(calls.map((r) => r.url.path), ['/search', '/search', '/extract']);
    },
  );
  test(
    'partial failure still delivers the available original, even with browser disabled',
    () async {
      partial = true;
      await db.setSetting('simulated_phone_enabled', '0');
      final result = await run();
      expect(result.resultCount, 1);
      expect(result.webEvidence.single.url, a);
      expect(result.displayText, contains('读取部分失败'));
      expect(result.promptData, contains('未读正文'));
      expect(
        await (await db.database).query('companion_browser_visits'),
        isEmpty,
      );
    },
  );
  test(
    'restoring an archive cannot grant or revoke local paid web consent',
    () async {
      const key = WebTrace.recoverySetting;
      final rescue = WebTrace.recovery(db, config);
      final source = await db.exportPortableState();
      final tables = source['tables'] as Map;
      final rows = tables['settings'] as List;
      tables['settings'] = [
        ...rows,
        {'key': key, 'value': '1'},
      ];
      await db.importAll(source);
      expect(await rescue.allowed(), isFalse, reason: 'fresh device');
      await db.setSetting(key, '0');
      await db.importAll(source);
      expect(await db.getSetting(key), '0', reason: 'previously revoked');
      await db.setSetting(key, '1');
      final portable = await db.exportPortableState();
      final settings = (portable['tables'] as Map)['settings'] as List;
      expect(settings.map((row) => row['key']), isNot(contains(key)));
      tables['settings'] = [
        ...rows,
        {'key': key, 'value': '0'},
      ];
      await db.importAll(source);
      expect(await rescue.allowed(), isTrue, reason: 'local opt-in');
      await db.importAll(portable);
      expect(await rescue.allowed(), isTrue, reason: 'archive without key');
    },
  );

  test(
    'the paid route is off by default and observes revocation, with separate prompt-free notices',
    () async {
      final rescue = WebTrace.recovery(db, config);
      expect(await rescue.allowed(), isFalse);
      await db.setSetting(WebTrace.recoverySetting, '1');
      expect(await rescue.allowed(), isTrue);
      await db.setSetting(WebTrace.recoverySetting, '0');
      expect(await rescue.allowed(), isFalse);
      await WebTrace.record(db, const [
        WebStage(
          stage: 'compact',
          service: 'agnes',
          error: 'agnes_http_503',
          statusCode: 503,
        ),
        WebStage(
          stage: 'compact',
          service: 'deepseek',
          recovery: true,
          input: 2,
          output: 2,
        ),
      ], context: 'autonomous');
      expect(await WebTrace.latestWarning(db), contains('DeepSeek整理补回2项'));
      expect(
        WebTrace.notice(const [
          WebStage(stage: 'search', service: 'tavily', error: 'cancelled'),
        ]),
        isEmpty,
      );
      expect(await config.readAgnesModel(), 'agnes-3.0-flash');
      await config.writeAgnesModel('agnes-2.5-flash');
      expect(await config.readAgnesModel(), 'agnes-2.5-flash');
    },
  );
}
