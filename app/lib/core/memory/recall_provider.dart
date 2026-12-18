import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../storage/secure_config.dart';

class RecallFailure implements Exception {
  const RecallFailure(this.message);
  final String message;
  @override
  String toString()=>message;
}

/// Device-only opt-in. Never read a vision credential bound to a proxy as a
/// DashScope key. No API secrets or cloud permission go into the brain backup.
class RecallSettings {
  const RecallSettings({this.enabled=false,this.cloud=false,this.events=true,
    this.dense=true,this.rerank=true});
  final bool enabled,cloud,events,dense,rerank;
  static const _store=FlutterSecureStorage(aOptions:AndroidOptions());
  static const _flags='private_original_recall_v1';
  static Future<RecallSettings> read() async {
    final raw=await _store.read(key:_flags);
    if(raw==null) return const RecallSettings();
    final m=jsonDecode(raw) as Map;
    return RecallSettings(enabled:m['enabled']==true,cloud:m['cloud']==true,
        events:m['events']!=false,dense:m['dense']!=false,rerank:m['rerank']!=false);
  }
  Future<void> save()=>_store.write(key:_flags,value:jsonEncode({
    'enabled':enabled,'cloud':cloud,'events':events,'dense':dense,'rerank':rerank,
  }));
  static bool official(Uri uri)=>uri.scheme=='https' && uri.port==443 &&
      uri.userInfo.isEmpty && !uri.hasQuery && !uri.hasFragment &&
      (uri.host=='dashscope.aliyuncs.com' ||
          RegExp(r'^[a-z0-9][a-z0-9-]*\.cn-beijing\.maas\.aliyuncs\.com$').hasMatch(uri.host)) &&
      uri.path=='/compatible-mode/v1/chat/completions';
  static Future<QwenRecallClient> connect() async {
    final profile=await SecureConfig.instance.readVisionProfile();
    final uri=Uri.tryParse(profile.endpoint);
    if(profile.apiKey.trim().isEmpty || uri==null || !official(uri)){
      throw const RecallFailure('请先在千问识图中配置百炼北京官方地址和 API Key。');
    }
    return QwenRecallClient(uri.host,profile.apiKey.trim());
  }
}

class QwenRecallClient {
  QwenRecallClient(this._host,this._key);
  final String _host,_key;
  static const embedding='qwen3.7-text-embedding';
  static const reranker='qwen3.7-text-rerank';
  static const dimensions=1024;
  int tokens=0,calls=0,missing=0;

  Future<Map> _post(String path,Map data,Duration budget) async {
    if(budget.inMilliseconds<1) throw const RecallFailure('千问检索超时');
    final http=HttpClient()..connectionTimeout=budget;
    Future<Map> send() async {
      final req=await http.postUrl(Uri.https(_host,path));
      req.followRedirects=false;
      req.headers.contentType=ContentType.json;
      req.headers.set(HttpHeaders.authorizationHeader,'Bearer $_key');
      req.add(utf8.encode(jsonEncode(data)));
      calls++;
      final res=await req.close();
      if(res.statusCode!=200) throw RecallFailure('千问检索 HTTP ${res.statusCode}，请检查额度、权限和服务状态。');
      final bytes=BytesBuilder(copy:false);
      await for(final block in res){
        bytes.add(block);
        if(bytes.length>2*1024*1024) throw const FormatException();
      }
      final result=jsonDecode(utf8.decode(bytes.takeBytes())) as Map;
      final total=result['usage']?['total_tokens'];
      if(total is int && total>=0){tokens+=total;}else{missing++;}
      return result;
    }
    try{
      return await send().timeout(budget);
    } on RecallFailure {
      rethrow;
    } on TimeoutException {
      throw const RecallFailure('千问检索超时');
    } catch (_){
      throw const RecallFailure('千问检索连接失败或返回数据异常');
    } finally {
      http.close(force:true);
    }
  }

  static List<T> ordered<T>(Object? raw,int size,T Function(Map) read) {
    const fail=RecallFailure('千问检索返回数量或序号不完整');
    if(raw is! List || raw.length!=size) throw fail;
    final rows=<int,T>{};
    for(final row in raw){
      if(row is! Map) throw fail;
      final i=row['index'];
      if(i is! int || i<0 || i>=size || rows.containsKey(i)) throw fail;
      rows[i]=read(row);
    }
    return List.generate(size,(i)=>rows[i] as T);
  }

  static Float32List vector(Map row) {
    final v=row['embedding'];
    const fail=RecallFailure('千问向量长度或数值异常');
    if(v is! List || v.length!=dimensions || !v.every((n)=>n is num && n.isFinite)) throw fail;
    final f=Float32List.fromList(v.map((n)=>(n as num).toDouble()).toList());
    if(!f.every((n)=>n.isFinite) || !f.any((n)=>n!=0)) throw fail;
    return f;
  }
  Future<List<Float32List>> embed(List<String> texts,Duration budget) async {
    if(texts.isEmpty || texts.length>20) throw ArgumentError('batch');
    final r=await _post('/compatible-mode/v1/embeddings',{
      'model':embedding,'input':texts,'dimensions':dimensions,'encoding_format':'float',
    },budget);
    return ordered(r['data'],texts.length,vector);
  }
  Future<List<double>> rank(String query,List<String> texts,Duration budget) async {
    final r=await _post('/compatible-api/v1/reranks',{
      'model':reranker,'query':query,'documents':texts,
      'top_n':texts.length,'return_documents':false,
    },budget);
    return ordered(r['results'],texts.length,(row){
      final v=row['relevance_score'];
      if(v is! num || !v.isFinite) throw const RecallFailure('千问重排分数异常');
      return v.toDouble();
    });
  }
}
