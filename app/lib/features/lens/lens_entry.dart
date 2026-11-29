import 'dart:math' as math;
import 'package:flutter/material.dart';

/// A static, resolution-independent skyline. Stars and meteors repaint their
/// own layer; the hundreds of facade lines stay on the cached city layer.
class LensEntry extends StatefulWidget {
  const LensEntry({super.key, required this.onStart});
  final Future<void> Function(bool travel) onStart;
  @override
  State<LensEntry> createState() => _LensEntryState();
}

class _LensEntryState extends State<LensEntry> {
  bool travel = false, launching = false;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), c = theme.colorScheme;
    return Scaffold(backgroundColor: c.surface, body: SafeArea(child: LayoutBuilder(
      builder: (_, bounds) => SingleChildScrollView(child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: bounds.maxHeight),
        child: Column(children: [
          SizedBox(height: math.max(185.0, bounds.maxHeight - 320),
            child: Stack(fit: StackFit.expand, children: [
              DecoratedBox(decoration: BoxDecoration(gradient: LinearGradient(
                begin: Alignment.topCenter, end: Alignment.bottomCenter,
                colors: [const Color(0xff181929), Color.lerp(c.surface, c.primary, .25)!, const Color(0xff927481)]))),
              const RepaintBoundary(child: CustomPaint(painter: _City())),
              if (!launching) const _NightSky(),
              Positioned(left: 6, right: 16, top: 5, child: Row(children: [
                const BackButton(color: Colors.white),
                const CircleAvatar(radius: 15, backgroundImage: AssetImage('assets/appearance/chat_avatar.webp')),
                const SizedBox(width: 9), Text('镜头模式', style: theme.textTheme.titleMedium?.copyWith(color: Colors.white)),
              ])),
            ])),
          Container(width: double.infinity, transform: Matrix4.translationValues(0, -16, 0),
            padding: const EdgeInsets.fromLTRB(20, 22, 20, 0),
            decoration: BoxDecoration(color: c.surface, borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
              border: Border(top: BorderSide(color: c.outlineVariant))),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text('想怎么一起看？',style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 16),
              for (final option in [false, true]) Padding(padding: const EdgeInsets.only(bottom: 9),
                child: Semantics(selected: travel == option, button: true, child: Material(
                  color: travel == option ? Color.alphaBlend(c.primary.withAlpha(38), c.surfaceContainerHigh) : c.surfaceContainer,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(17), side: BorderSide(
                    color: travel == option ? c.primary.withAlpha(155) : c.outlineVariant)),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(onTap: launching ? null : () => setState(() => travel = option),
                    child: Padding(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                      child: Row(children: [
                        Container(width: 42, height: 42, decoration: BoxDecoration(
                          color: travel == option ? c.primary : c.surfaceContainerHighest, borderRadius: BorderRadius.circular(13)),
                          alignment: Alignment.center,
                          child: option ? CustomPaint(size: const Size.square(24),
                            painter: _RouteMark(travel == option ? c.onPrimary : c.onSurfaceVariant))
                            : Icon(Icons.visibility_outlined,color: travel == option ? c.onPrimary : c.onSurfaceVariant)),
                        const SizedBox(width: 12),
                        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(option ? '随行' : '观察',style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                          Text(option ? '看到有意思的，我会偶尔开口。' : '你问，我就答。',style:theme.textTheme.bodySmall),
                        ])),
                        Icon(travel == option ? Icons.check_circle : Icons.circle_outlined,
                          color: travel == option ? c.primary : c.outline, size: 20),
                      ])))))),
              const SizedBox(height: 5),
              FilledButton.icon(style: FilledButton.styleFrom(minimumSize: const Size(0,50)),
                onPressed: launching ? null : () async {
                  setState(() => launching = true);
                  try { await widget.onStart(travel); } finally { if (mounted) setState(() => launching = false); }
                }, icon: const Icon(Icons.arrow_forward_rounded,size: 19), label: Text(travel ? '开始随行' : '开始观察')),
            ])),
        ]),
      )),
    )));
  }
}

class _City extends CustomPainter {
  const _City();
  @override
  void paint(Canvas canvas, Size size) {
    final rnd = math.Random(481);
    final scale = size.width / 500;
    canvas.save();
    canvas.translate(0, size.height-275*scale);
    canvas.scale(scale);
    final p = Paint();
    void line(double x, double y, double endX, double endY, Color color, double width) {
      canvas.drawLine(Offset(x,y),Offset(endX,endY),p..color=color..strokeWidth=width);
    }
    for (var layer=0;layer<3;layer++) {
      double x=-10;
      while (x<500) {
        final width=(layer==0 ? 10 : 22)+rnd.nextInt(layer==0 ? 15 : 27).toDouble();
        final top=(layer==0 ? 142 : layer==1 ? 122 : 169)+rnd.nextInt(52).toDouble();
        final steps=rnd.nextBool();
        final path=Path()..moveTo(x,247)..lineTo(x,top+9);
        if(steps){path..lineTo(x+width*.2,top+9)..lineTo(x+width*.2,top)..lineTo(x+width*.76,top)..lineTo(x+width*.76,top+5);}
        path..lineTo(x+width,top+(steps?5:1))..lineTo(x+width,247)..close();
        canvas.drawPath(path,p..color=[const Color(0xff655a70),const Color(0xff494359),const Color(0xff323143)][layer]);
        if(layer>0){
          canvas.save();canvas.clipPath(path);
          for (double k=x+2;k<x+width;k+=3) {
            line(k,top,k,247,const Color(0x75c3aec9),.7);
            for (double y=top+7;y<243;y+=7) {
              if(rnd.nextDouble()<.105) line(k,y,k,y+2.8,const Color(0xb3e0bdad),1.1);
            }
          }
          canvas.restore();
        }
        x+=width-1;
      }
      if(layer==1) {
        final tower=Path()..moveTo(102,244)..lineTo(109,73)..lineTo(117,65)..lineTo(127,73)..lineTo(136,244)..close();
        canvas.drawPath(tower,p..color=const Color(0xff71667e));
        line(117,66,117,26,const Color(0xffbeadba),1);
        for(double x=103;x<136;x+=2.8) {
          final t=(x-103)/33;
          line(109+17*t,73-6*(1-(2*t-1).abs()),x,243,t<.5?const Color(0xffc6acb8):const Color(0xff968da6),.85);
        }
      }
    }
    canvas.drawRect(const Rect.fromLTWH(0,246,500,30),p..color=const Color(0xff3d3749));
    for(int i=0;i<90;i++) {
      final x=rnd.nextDouble()*500, y=248+rnd.nextDouble()*26;
      line(x,y,x+2+rnd.nextDouble()*9,y,const Color(0x559e91ac),.85);
    }
    canvas.restore();
  }
  @override
  bool shouldRepaint(_City old)=>false;
}

class _NightSky extends StatefulWidget {
  const _NightSky();
  @override
  State<_NightSky> createState()=>_NightSkyState();
}

class _NightSkyState extends State<_NightSky> with SingleTickerProviderStateMixin {
  late final clock=AnimationController(vsync:this,duration:const Duration(seconds:30));
  @override
  void didChangeDependencies(){
    super.didChangeDependencies();
    if(MediaQuery.disableAnimationsOf(context) || !TickerMode.of(context)){clock.stop();}
    else if(!clock.isAnimating){clock.repeat();}
  }
  @override
  void dispose(){clock.dispose();super.dispose();}
  @override
  Widget build(BuildContext context)=>IgnorePointer(child:RepaintBoundary(
    child:CustomPaint(painter:_Stars(clock))));
}

class _Stars extends CustomPainter {
  _Stars(this.clock):super(repaint:clock);
  final Animation<double> clock;
  @override
  void paint(Canvas canvas,Size size){
    final p=Paint(),random=math.Random(520);
    final time=clock.value*30;
    for(int i=0;i<46;i++){
      final point=Offset(random.nextDouble()*size.width,random.nextDouble()*size.height*.58);
      final phase=(time/10+i*.13)%1;
      final shine=i%9==0 ? math.max(0.0,1-(phase-.5).abs()*14) : 0.0;
      canvas.drawCircle(point,.48+random.nextDouble()*.46+shine*.42,p..color=Color.fromRGBO(244,231,255,.38+shine*.54));
    }
    final pass=(time+5)%10;
    if(pass<.85 && clock.isAnimating){
      final progress=pass/.85;
      final start=Offset(size.width*([.80,.62,.94][((time+5)~/10)%3]),size.height*.13);
      final pos=start+Offset(-size.width*.31,size.height*.15)*progress;
      final tail=pos+Offset(size.width*.13,-size.height*.063);
      p..strokeWidth=1.4..shader=LinearGradient(colors:[const Color(0x00f5e9ff),Color.fromRGBO(245,233,255,math.sin(math.pi*progress))],
        begin:Alignment.topRight,end:Alignment.bottomLeft).createShader(Rect.fromPoints(pos,tail));
      canvas.drawLine(pos,tail,p);p.shader=null;
    }
    final rect=Rect.fromLTRB(23,62,size.width-23,size.height-39);
    if(rect.height<35)return;
    p..color=const Color(0x88ede3fb)..strokeWidth=1..style=PaintingStyle.stroke;
    for(final dx in [-1,1]){for(final dy in [-1,1]){
      final corner=Offset(dx<0?rect.left:rect.right,dy<0?rect.top:rect.bottom);
      canvas.drawPath(Path()..moveTo(corner.dx+dx*-15,corner.dy)..lineTo(corner.dx,corner.dy)..lineTo(corner.dx,corner.dy+dy*-15),p);
    }}
    canvas.drawCircle(rect.center,14,p..color=const Color(0x55ede3fb));
    canvas.drawCircle(rect.center,1.5,p..style=PaintingStyle.fill..color=const Color(0xbbeee4ff));
  }
  @override
  bool shouldRepaint(_Stars old)=>clock!=old.clock;
}

class _RouteMark extends CustomPainter {
  const _RouteMark(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24, size.height / 24);
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1.6;
    canvas.drawCircle(const Offset(6.2, 17.8), 1.7, stroke);
    canvas.drawCircle(const Offset(17.8, 6.2), 1.7, stroke);
    canvas.drawPath(Path()..moveTo(7.9, 17.8)..lineTo(11.6, 17.8)
      ..arcToPoint(const Offset(15.6, 13.8), radius: const Radius.circular(4), clockwise: false)
      ..lineTo(15.6, 8), stroke);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_RouteMark old) => old.color != color;
}
