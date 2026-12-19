import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:crypto/crypto.dart';
import '../models/message_attachment.dart';
import '../storage/message_attachment_storage.dart';

/// Detail tiles are transient, overlap slightly, and never carry file metadata.
abstract final class ChatImageTiles {
  static bool wantsDetail(int width,int height,String caption) =>
      math.max(width,height)>=1500 && math.max(width,height)>=math.min(width,height)*1.9 ||
      RegExp(r'读图|截图|长图|聊天记录|识字|文字|全文|转录|逐字|写了什么|写的什么|表格|翻译|看清|OCR',caseSensitive:false).hasMatch(caption);

  static Future<List<Uint8List>> prepare(MessageAttachment attachment,
      MessageAttachmentStorage storage) async {
    final width=attachment.width, height=attachment.height;
    if (attachment.blobId.isEmpty || width<=0 || height<=0 ||
        math.max(width,height)<=1000 || attachment.byteSize>32*1024*1024) return const [];
    final file=await storage.fileFor(attachment.originalPath);
    if (!await file.exists()) return const [];
    final bytes=await file.readAsBytes();
    if (sha256.convert(bytes).toString()!=attachment.blobId) {
      throw StateError('原图已改变，请重新选择图片');
    }
    try {
      return await render(bytes,width,height);
    } on Exception {
      // A usable overview is still available when a local codec can't tile.
      return const [];
    }
  }

  static Future<List<Uint8List>> render(Uint8List bytes,int width,int height) async {
    final vertical=height>=width;
    final scale=math.min(1.0,math.min(1080/math.min(width,height),4800/math.max(width,height)));
    final codec=await ui.instantiateImageCodec(bytes,
        targetWidth:math.max(1,(width*scale).round()),
        targetHeight:math.max(1,(height*scale).round()));
    ui.Image? image;
    try {
      image=(await codec.getNextFrame()).image;
      final side=vertical?image.height:image.width;
      final results=<Uint8List>[];
      var total=0;
      for(var offset=0;offset<side;offset+=1200) {
        final start=math.max(0,offset-40);
        final end=math.min(side,offset+1240);
        final w=vertical?image.width:end-start, h=vertical?end-start:image.height;
        final recorder=ui.PictureRecorder();
        final canvas=ui.Canvas(recorder);
        canvas.drawImage(image,vertical ? ui.Offset(0,-start.toDouble()) : ui.Offset(-start.toDouble(),0),ui.Paint());
        final picture=recorder.endRecording();
        ui.Image? tile;
        try {
          tile=await picture.toImage(w,h);
          final data=await tile.toByteData(format:ui.ImageByteFormat.png);
          if(data==null || (total+=data.lengthInBytes)>6*1024*1024) return const [];
          results.add(data.buffer.asUint8List(data.offsetInBytes,data.lengthInBytes));
        } finally { tile?.dispose(); picture.dispose(); }
        if(end==side) break;
      }
      return results;
    } finally {image?.dispose(); codec.dispose();}
  }
}
