import 'dart:convert';
import 'package:crypto/crypto.dart';

/// One share owns these hashes. Each success survives the next failure.
abstract final class VideoNotes {
  static const mergeLimit = 12000;

  static Future<String> merge(List<String> segments, Map<String,String> cache, {
    required String note,
    required Future<String> Function(String chunk) compress,
    required Future<void> Function() save,
    required void Function() boundary,
  }) async {
    var notes = segments;
    while (notes.length>1 && notes.join('\n').length>mergeLimit) {
      final reduced=<String>[];
      for(var i=0;i<notes.length;) {
        boundary();
        var end=i;
        var size=0;
        // Always consume at least two when available, even for a verbose
        // pair. A final singleton carries over without a paid rewrite.
        while(end<notes.length && end-i<8 &&
            (end-i<2 || size+notes[end].length<=mergeLimit)) {
          size+=notes[end++].length+1;
        }
        final chunk=notes.sublist(i,end);
        i=end;
        if(chunk.length==1) { reduced.add(chunk.single); continue; }
        final key=sha256.convert(utf8.encode(jsonEncode([1,note,chunk]))).toString();
        final cached=cache[key];
        if(cached!=null && cached.trim().isNotEmpty) {
          reduced.add(cached);
        } else {
          final result=await compress(chunk.join('\n'));
          cache[key]=result;
          reduced.add(result);
          await save();
        }
      }
      notes=reduced;
    }
    return notes.join('\n');
  }

  /// Keep a query-centred excerpt of each type. Never cut in the middle
  /// of a surrogate pair. Timed captions outrank a generic minute heading.
  static String excerpt(String text, String question, int limit, {int? timeMs}) {
    if(text.length<=limit) return text;
    final clean=question.replaceAll(RegExp(r'视频|刚才|字幕|什么|里面|这个|画面|说了|哪句|有没有|怎么|一下|时刻|看看'), ' ');
    final terms=<String>{};
    for(final m in RegExp(r'[A-Za-z0-9]{2,}|[\u3400-\u9fff]{2,}').allMatches(clean)) {
      final w=m[0]!;
      if(!RegExp(r'^[\u3400-\u9fff]').hasMatch(w)) {terms.add(w);continue;}
      for(var i=0;i<w.length-1 && terms.length<32;i++) { terms.add(w.substring(i,i+2)); }
      if(terms.length>=32) break;
    }
    var best=0, pos=0, anchor=0;
    final stamp=RegExp(r'\[(\d{1,3}):([0-5]\d)(?:\.(\d{3}))?');
    for(final line in text.split('\n')) {
      final ts=stamp.firstMatch(line);
      var timing=0;
      if(ts!=null && timeMs!=null) {
        final at=(int.parse(ts[1]!)*60+int.parse(ts[2]!))*1000+int.parse(ts[3]??'0');
        timing=60000-(at-timeMs).abs().clamp(0,60000).toInt();
      }
      final lower=line.toLowerCase();
      for(var start=0; start<line.length; start+=240) {
        final slice=lower.substring(start,(start+256).clamp(0,lower.length).toInt());
        final hits=terms.where((q)=>slice.contains(q.toLowerCase())).length;
        final score=hits*5000+timing;
        if(score>best) { best=score; anchor=pos+start; }
      }
      pos+=line.length+1;
    }
    var start=(anchor-limit~/3).clamp(0,text.length-limit).toInt();
    var end=start+limit;
    if(start>0 && (text.codeUnitAt(start)&0xfc00)==0xdc00) start++;
    if(end<text.length && (text.codeUnitAt(end)&0xfc00)==0xdc00) end--;
    return '${start>0?"…":""}${text.substring(start,end)}${end<text.length?"…":""}';
  }

  static String evidence(Map row, String question, {int? timeMs, bool review=false}) {
    final note=row['note'] as String? ?? '';
    final source=row['source'] as String? ?? '';
    final lines=source.split('\n');
    final layout=lines.indexWhere((s)=>s.startsWith('画面采样（毫秒）'));
    final transcript=layout<0?source:lines.take(layout).join('\n');
    return [
      if(note.isNotEmpty) excerpt(note,question,review?700:1600,timeMs:timeMs),
      if(transcript.isNotEmpty) excerpt(transcript,question,review?1100:2300,timeMs:timeMs),
      if(!review && layout>=0) excerpt(lines.skip(layout).join('\n'),question,350),
    ].join('\n');
  }
}
