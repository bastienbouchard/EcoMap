import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _prefKey = 'coach_mark_v1_done';

class CoachMarkOverlay extends StatefulWidget {
  final VoidCallback onDone;
  const CoachMarkOverlay({super.key, required this.onDone});

  static Future<bool> shouldShow() async {
    final p = await SharedPreferences.getInstance();
    return !(p.getBool(_prefKey) ?? false);
  }

  static Future<void> markDone() async {
    final p = await SharedPreferences.getInstance();
    await p.setBool(_prefKey, true);
  }

  @override
  State<CoachMarkOverlay> createState() => _CoachMarkOverlayState();
}

class _CoachMarkOverlayState extends State<CoachMarkOverlay>
    with SingleTickerProviderStateMixin {
  int _step = 0;
  late AnimationController _ctrl;
  late Animation<double> _fade;

  static const _steps = [
    _Step(
      icon: Icons.forest_rounded,
      color: Color(0xFF66BB6A),
      title: 'Bienvenue dans OrignalScan',
      desc:
          'Cette visite rapide te présente les outils disponibles sur la carte.\nTu peux passer en tout temps.',
      spot: null,
    ),
    _Step(
      icon: Icons.push_pin_rounded,
      color: Color(0xFFFF6B35),
      title: 'Observations',
      desc:
          'Enregistre ce que tu vois sur le terrain : orignal aperçu, trace fraîche, frottis, ravage. Toutes tes observations sont synchronisées avec ton groupe.',
      spot: Alignment(0.88, -0.3),
    ),
    _Step(
      icon: Icons.local_fire_department,
      color: Color(0xFFFF6B35),
      title: 'Zones chaudes (Hotspots)',
      desc:
          'L\'IA analyse la carte écoforestière et identifie les secteurs les plus favorables à l\'orignal selon le couvert et la strate végétale.',
      spot: Alignment(0.88, -0.1),
    ),
    _Step(
      icon: Icons.cabin,
      color: Color(0xFFFF6B35),
      title: 'Points d\'affût',
      desc:
          'Repère les corridors de déplacement naturels — entre peuplements, en lisière ou près de l\'eau — où l\'orignal circule le plus souvent.',
      spot: Alignment(0.88, 0.05),
    ),
    _Step(
      icon: Icons.view_in_ar,
      color: Color(0xFFFF6B35),
      title: 'Salines',
      desc:
          'L\'algorithme analyse le terrain et identifie les meilleurs endroits pour installer une saline — en bordure de couvert forestier, près des zones de broutage et à l\'abri des vents dominants.',
      spot: Alignment(0.88, 0.22),
    ),
    _Step(
      icon: Icons.water_drop_rounded,
      color: Color(0xFF29B6F6),
      title: 'Souilles LiDAR',
      desc:
          'Utilise les données LiDAR du gouvernement du Québec pour détecter les zones humides où l\'orignal se vautre. Fonctionne aussi hors réseau si tu as téléchargé ton territoire.',
      spot: Alignment(0.88, 0.38),
    ),
    _Step(
      icon: Icons.route_rounded,
      color: Color(0xFFFF6B35),
      title: 'Parcours de chasse',
      desc:
          'Planifie ton trajet à l\'avance et charge-le sur la carte pour le suivre sur le terrain.',
      spot: Alignment(0.88, 0.53),
    ),
    _Step(
      icon: Icons.fiber_manual_record,
      color: Color(0xFFFF6B35),
      title: 'Suivi GPS',
      desc:
          'Enregistre ton déplacement en temps réel. Consulte ensuite tes tracés dans le Registre pour analyser tes sorties.',
      spot: Alignment(0.88, 0.67),
    ),
    _Step(
      icon: Icons.wifi_off_rounded,
      color: Colors.white,
      title: 'Zone hors réseau',
      desc:
          'Télécharge la carte satellite, écoforestière et les données LiDAR de ton territoire. Tout fonctionne ensuite sans connexion, même au fond du bois.',
      spot: Alignment(0.75, -0.65),
    ),
  ];

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 300));
    _fade = CurvedAnimation(parent: _ctrl, curve: Curves.easeInOut);
    _ctrl.forward();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _next() {
    if (_step < _steps.length - 1) {
      _ctrl.reverse().then((_) {
        setState(() => _step++);
        _ctrl.forward();
      });
    } else {
      _finish();
    }
  }

  void _finish() {
    CoachMarkOverlay.markDone();
    widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final step = _steps[_step];
    final isFirst = _step == 0;
    final isLast = _step == _steps.length - 1;

    return FadeTransition(
      opacity: _fade,
      child: Stack(
        children: [
          // Dark overlay with spotlight
          CustomPaint(
            size: size,
            painter: _SpotlightPainter(
              spot: step.spot,
              screenSize: size,
              radius: 44.0,
            ),
          ),
          // Absorb taps outside card
          Positioned.fill(
            child: GestureDetector(
              onTap: _next,
              behavior: HitTestBehavior.translucent,
            ),
          ),
          // Card
          Positioned(
            left: 20,
            right: 20,
            bottom: MediaQuery.of(context).padding.bottom + (isFirst ? 80 : 60),
            child: GestureDetector(
              onTap: () {}, // absorb taps on card itself
              child: _buildCard(step, isFirst, isLast, size),
            ),
          ),
          // Step dots
          Positioned(
            bottom: MediaQuery.of(context).padding.bottom + 24,
            left: 0,
            right: 0,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: List.generate(_steps.length, (i) => AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                width: i == _step ? 20 : 7,
                height: 7,
                margin: const EdgeInsets.symmetric(horizontal: 3),
                decoration: BoxDecoration(
                  color: i == _step
                      ? step.color
                      : Colors.white.withOpacity(0.3),
                  borderRadius: BorderRadius.circular(4),
                ),
              )),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCard(_Step step, bool isFirst, bool isLast, Size size) {
    return Container(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 20),
      decoration: BoxDecoration(
        color: const Color(0xFF1C1C1E),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: step.color.withOpacity(0.4), width: 1.5),
        boxShadow: [
          BoxShadow(
            color: step.color.withOpacity(0.2),
            blurRadius: 24,
            spreadRadius: 2,
          ),
          BoxShadow(
            color: Colors.black.withOpacity(0.6),
            blurRadius: 16,
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: step.color.withOpacity(0.15),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: step.color.withOpacity(0.4)),
                ),
                child: Icon(step.icon, color: step.color, size: 22),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Text(
                  step.title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.3,
                  ),
                ),
              ),
              Text(
                '${_step + 1}/${_steps.length}',
                style: TextStyle(
                  color: Colors.white.withOpacity(0.4),
                  fontSize: 12,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Text(
            step.desc,
            style: TextStyle(
              color: Colors.white.withOpacity(0.80),
              fontSize: 14.5,
              height: 1.5,
            ),
          ),
          const SizedBox(height: 20),
          Row(
            children: [
              TextButton(
                onPressed: _finish,
                style: TextButton.styleFrom(
                  foregroundColor: Colors.white38,
                  padding: EdgeInsets.zero,
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text('Passer', style: TextStyle(fontSize: 14)),
              ),
              const Spacer(),
              GestureDetector(
                onTap: _next,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 11),
                  decoration: BoxDecoration(
                    color: step.color,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    isLast ? 'Terminé' : 'Suivant',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Step {
  final IconData icon;
  final Color color;
  final String title;
  final String desc;
  final Alignment? spot; // null = no spotlight (welcome)

  const _Step({
    required this.icon,
    required this.color,
    required this.title,
    required this.desc,
    required this.spot,
  });
}

class _SpotlightPainter extends CustomPainter {
  final Alignment? spot;
  final Size screenSize;
  final double radius;

  const _SpotlightPainter({
    required this.spot,
    required this.screenSize,
    required this.radius,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final bg = Paint()..color = Colors.black.withOpacity(0.72);

    if (spot == null) {
      canvas.drawRect(Offset.zero & size, bg);
      return;
    }

    // Convert Alignment to pixel position
    final cx = (spot!.x * 0.5 + 0.5) * size.width;
    final cy = (spot!.y * 0.5 + 0.5) * size.height;
    final center = Offset(cx, cy);

    // Draw overlay with hole via save-layer approach
    canvas.saveLayer(Offset.zero & size, Paint());
    canvas.drawRect(Offset.zero & size, bg);

    // Cut spotlight hole
    final holePaint = Paint()
      ..color = Colors.transparent
      ..blendMode = BlendMode.clear;

    // Soft edge: larger clear circle for glow
    canvas.drawCircle(
      center,
      radius + 18,
      Paint()
        ..color = Colors.black.withOpacity(0.0)
        ..blendMode = BlendMode.clear,
    );

    // Core clear hole
    canvas.drawCircle(center, radius, holePaint);

    canvas.restore();

    // Glowing ring around spotlight
    final ringPaint = Paint()
      ..color = Colors.white.withOpacity(0.25)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    canvas.drawCircle(center, radius + 4, ringPaint);

    // Pulsing outer ring
    final outerRingPaint = Paint()
      ..color = Colors.white.withOpacity(0.1)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    canvas.drawCircle(center, radius + 14, outerRingPaint);
  }

  @override
  bool shouldRepaint(_SpotlightPainter old) =>
      old.spot != spot || old.radius != radius;
}
