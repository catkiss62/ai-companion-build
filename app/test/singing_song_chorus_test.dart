import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_companion_localfirst/features/singing/song_chorus.dart';
import 'package:ai_companion_localfirst/features/singing/song_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Preview extends SongRecording {
  _Preview()
    : super(
        file: File('test.mp3'),
        title: '试听',
        artist: '',
        provider: '网易云音乐',
        pageUrl: 'https://music.163.com/song?id=13',
        durationMs: 180000,
      );
  @override
  bool get isPreview => true;
}

void main() {
  SongRecording recording({
    String provider = '网易云音乐',
    String page = 'https://music.163.com/song?id=13',
    int? duration = 180000,
  }) => SongRecording(
    file: File('verified-reference.mp3'),
    title: '同名歌曲',
    artist: '歌手',
    provider: provider,
    pageUrl: page,
    durationMs: duration,
  );
  Map<String, int> marker(int start, int end, [int id = 13]) => {
    'id': id,
    'startTime': start,
    'endTime': end,
  };
  http.Response json(Object obj) =>
      http.Response.bytes(utf8.encode(jsonEncode(obj)), 200);
  SongChorusSource withRequest(
    Future<http.Response> Function(http.Request r) callback,
  ) => SongChorusSource(clientFactory: () => MockClient(callback));
  Future<({int startMs, int endMs})?> resolve(SongChorusSource source) =>
      source.resolveChorus(recording(), isCancelled: () => false);


  for(final qqReady in [true,false]){
    test('AUD7 chorus routing $qqReady',()async{
      final work=await Directory.systemTemp.createTemp('audit-chorus-');
      addTearDown(()async{await work.delete(recursive:true);});
      const title='测试歌曲';
      final sample=[...ascii.encode('ID3'),...List<int>.filled(2048,0)];
      var net=0,markers=0;
      final src=SongSource(clientFactory:()=>MockClient((r)async{
        if(r.url.host=='c.y.qq.com'){
          return json({'data':{'song':{'list':[
            if(qqReady){'songmid':'best','songname':title,'singer':[{'name':'歌手'}],'pay':{'payplay':0}}
          ]}}});
        }
        if(r.url.host=='u.y.qq.com'){
          return json({'req_0':{'data':{'sip':['http://media.qq.com/'],'midurlinfo':[
            {'songmid':'best','result':0,'purl':'C400best.m4a'}
          ]}}});
        }
        if(r.url.host=='media.qq.com'||r.url.host=='music.126.net') return http.Response.bytes(sample,200);
        if(r.url.host=='music.163.com'){
          net++;
          if(r.url.path=='/api/song/enhance/player/url'){
            return json({'data':[{'id':13,'url':'https://music.126.net/source.mp3','size':sample.length,'code':200}]});
          }
          return json({'result':{'songs':[{'id':13,'name':title,'artists':[{'name':'歌手'}],'duration':180000}]}});
        }
        return json({'code':-1});
      }));
      try{
        final matched=await src.downloadSelection(title:title,directory:work,isCancelled:()=>false);
        final chorus=withRequest((r)async{
          markers++;
          return json({'code':200,'chorus':[marker(31000,67000)]});
        });
        final range=await chorus.resolveChorus(matched,isCancelled:()=>false);
        print('AUD7 sing chorus=$qqReady selected=${matched.provider} net=$net markers=$markers from=${range?.startMs} to=${range?.endMs}');
      } on SongSourceException {print('AUD7 sing chorus=$qqReady failed');}
    });
  }
  test('只查询已取得的完整录音 ID，重复副歌选择最早的一整段', () async {
    var count = 0;
    final source = withRequest((req) async {
      count++;
      expect(req.url.origin, 'https://music.163.com');
      expect(req.url.path, '/api/song/chorus');
      expect(req.url.queryParameters, {'ids': '[13]'});
      expect(req.headers.containsKey('cookie'), isFalse);
      expect(req.followRedirects, isFalse);
      return json({
        'code': 200,
        'chorus': [
          marker(1000, 15000, 52),
          marker(120000, 149000),
          marker(30000, 58000),
        ],
        'data': [marker(120000, 149000), marker(30000, 58000)],
      });
    });
    expect(await resolve(source), (startMs: 30000, endMs: 58000));
    expect(count, 1);
  });

  test('备用 data 数组按同录音 ID、单位和范围逐项校验', () async {
    final source = withRequest(
      (r) async => json({
        'code': 200,
        'data': [
          marker(22, 40),
          marker(-100, 13000),
          marker(174000, 182000),
          marker(4000, 3000),
          marker(0, 155000),
          marker(4000, 6500),
          marker(20000, 34000, 10),
          {'id': 13, 'startTime': '10000', 'endTime': 40000},
          marker(61000, 86000),
        ],
      }),
    );
    expect(await resolve(source), (startMs: 61000, endMs: 86000));
  });

  test('未知、错配、点标记、将整曲冒充副歌都返回待选', () async {
    for (final rows in [
      [],
      [marker(2000, 20000, 99)],
      [marker(2000, 2000)],
      [marker(45000, 59000)],
      [marker(0, 53500)],
      [marker(10, 53600)],
    ]) {
      final source = withRequest(
        (r) async => json({'code': 200, 'chorus': rows}),
      );
      expect(
        await source.resolveChorus(
          recording(duration: 53600),
          isCancelled: () => false,
        ),
        isNull,
      );
    }
  });

  test('其它平台、试听、时长未知以及非生产录音标识均不联网', () async {
    final source = withRequest((r) async => fail('不应联网 ${r.url}'));
    for (final track in [
      recording(
        provider: '哔哩哔哩',
        page: 'https://www.bilibili.com/video/BV17x411w7KC?p=2',
      ),
      recording(provider: 'QQ 音乐'),
      recording(page: 'https://evil.invalid/song?id=13'),
      recording(page: 'https://music.163.com/song?id=13&id=42'),
      recording(page: 'https://music.163.com/playlist?id=13'),
      recording(duration: null),
      _Preview(),
    ]) {
      expect(
        await source.resolveChorus(track, isCancelled: () => false),
        isNull,
      );
    }
  });

  test('网络错误、权限拒绝、非 JSON、过大响应均返回未知', () async {
    for (final response in [
      http.Response('forbidden', 403),
      http.Response('moved', 302),
      json({
        'code': -101,
        'data': [marker(20000, 40000)],
      }),
      http.Response('not-json', 200),
      http.Response(' ' * 65537, 200),
    ]) {
      expect(await resolve(withRequest((r) async => response)), isNull);
    }
    expect(
      await resolve(
        withRequest((r) async => throw http.ClientException('network')),
      ),
      isNull,
    );
  });

  test('关闭前或进行中的取消均不转换为副歌未知', () async {
    final started = Completer<void>(), completing = Completer<http.Response>();
    final source = withRequest((r) {
      started.complete();
      return completing.future;
    });
    var cancelled = false;
    await expectLater(
      source.resolveChorus(recording(), isCancelled: () => true),
      throwsA(isA<SongSourceException>()),
    );
    final task = source.resolveChorus(
      recording(),
      isCancelled: () => cancelled,
    );
    await started.future;
    cancelled = true;
    try {
      await expectLater(task, throwsA(isA<SongSourceException>()));
    } finally {
      completing.complete(
        json({
          'code': 200,
          'chorus': [marker(10000, 30000)],
        }),
      );
    }
  });
}
