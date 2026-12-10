import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/auth_service.dart';
import 'login_page.dart';
import 'map_page.dart';
import 'onboarding_page.dart';

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<double> _fogLift;
  late final Animation<double> _contentFade;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 4400),
    );

    // Fog lifts from covering entire screen to fully gone
    // 0.0 = fog covers everything, 1.0 = fully lifted off top
    _fogLift = TweenSequence([
      TweenSequenceItem(
        tween: Tween<double>(begin: 0.0, end: 1.1)
            .chain(CurveTween(curve: Curves.easeInOut)),
        weight: 68, // 0–2992ms
      ),
      TweenSequenceItem(
        tween: ConstantTween<double>(1.1),
        weight: 32, // 2992–4400ms (hold while content fades out)
      ),
    ]).animate(_ctrl);

    // Content fades in through the fog, holds, then fades out for transition
    _contentFade = TweenSequence([
      TweenSequenceItem(
        tween: Tween<double>(begin: 0.0, end: 1.0)
            .chain(CurveTween(curve: Curves.easeOut)),
        weight: 18, // 0–792ms (emerges through fog)
      ),
      TweenSequenceItem(tween: ConstantTween<double>(1.0), weight: 62),
      TweenSequenceItem(
        tween: Tween<double>(begin: 1.0, end: 0.0)
            .chain(CurveTween(curve: Curves.easeIn)),
        weight: 20, // last 880ms
      ),
    ]).animate(_ctrl);

    _ctrl.forward();

    Future.delayed(const Duration(milliseconds: 4400), () async {
      if (!mounted) return;
      final prefs = await SharedPreferences.getInstance();
      final onboardingDone = prefs.getBool('onboarding_done') ?? false;
      final isLoggedIn = AuthService.isLoggedIn;
      if (!mounted) return;

      Widget next = isLoggedIn ? const MapPage() : const LoginPage();

      Navigator.pushReplacement(
        context,
        PageRouteBuilder(
          pageBuilder: (ctx, __, ___) => onboardingDone
              ? next
              : OnboardingPage(onDone: () => Navigator.pushReplacement(
                  ctx,
                  MaterialPageRoute(builder: (_) => next),
                )),
          transitionDuration: const Duration(milliseconds: 300),
          transitionsBuilder: (_, anim, __, child) =>
              FadeTransition(opacity: anim, child: child),
        ),
      );
    });
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF070F0A),
      body: AnimatedBuilder(
        animation: _ctrl,
        builder: (_, __) => Stack(
          fit: StackFit.expand,
          children: [
            // Dark forest background
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color(0xFF040A06),
                    Color(0xFF091608),
                    Color(0xFF07120A),
                  ],
                ),
              ),
            ),
            // Logo and title — rendered beneath the fog
            Center(
              child: Opacity(
                opacity: _contentFade.value,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    RichText(
                      text: const TextSpan(children: [
                        TextSpan(
                          text: 'Orignal',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 32,
                            fontWeight: FontWeight.w300,
                            letterSpacing: 4,
                          ),
                        ),
                        TextSpan(
                          text: ' SCAN',
                          style: TextStyle(
                            color: Color(0xFFFF6B35),
                            fontSize: 32,
                            fontWeight: FontWeight.bold,
                            letterSpacing: 6,
                          ),
                        ),
                      ]),
                    ),
                    const SizedBox(height: 28),
                    ColorFiltered(
                      colorFilter: const ColorFilter.matrix([
                        -1,  0,  0, 0, 255,
                         0, -1,  0, 0, 255,
                         0,  0, -1, 0, 255,
                         0,  0,  0, 1,   0,
                      ]),
                      child: Image.asset('assets/logo.png', height: 260),
                    ),
                  ],
                ),
              ),
            ),
            // Fog overlay — lifts from covering all to gone
            CustomPaint(
              painter: _FogPainter(lift: _fogLift.value),
            ),
          ],
        ),
      ),
    );
  }
}

class _FogPainter extends CustomPainter {
  final double lift; // 0.0 = covers all, 1.0+ = fully risen off screen

  const _FogPainter({required this.lift});

  @override
  void paint(Canvas canvas, Size size) {
    if (lift >= 1.08) return;

    // fogBottomY: Y coordinate (from top) of the bottom edge of the fog mass.
    // As lift increases, this rises toward 0 (top of screen).
    // lift=0.0 → fogBottomY=size.height (fog covers all)
    // lift=0.5 → fogBottomY=size.height*0.5 (bottom half revealed)
    // lift=1.0 → fogBottomY=0 (fully risen)
    final fogBottomY = size.height * (1.0 - lift);

    // Height of the wispy, feathered bottom edge of the fog
    final wispH = size.height * 0.38;

    // Global opacity: fades out as fog nears the top
    final globalOpacity = lift >= 0.78
        ? (1.0 - ((lift - 0.78) / 0.30)).clamp(0.0, 1.0)
        : 1.0;

    if (globalOpacity <= 0) return;

    _drawFogLayer(
      canvas: canvas,
      size: size,
      fogBottomY: fogBottomY,
      wispH: wispH,
      bodyOpacity: 0.88 * globalOpacity,
      color: const Color(0xFFBBC9D7),
    );

    // Second slightly-ahead layer for depth
    final lift2 = (lift + 0.10).clamp(0.0, 2.0);
    if (lift2 < 1.08) {
      final fogBottomY2 = size.height * (1.0 - lift2);
      final globalOpacity2 = lift2 >= 0.78
          ? (1.0 - ((lift2 - 0.78) / 0.30)).clamp(0.0, 0.55)
          : 0.55;
      if (globalOpacity2 > 0) {
        _drawFogLayer(
          canvas: canvas,
          size: size,
          fogBottomY: fogBottomY2,
          wispH: size.height * 0.26,
          bodyOpacity: globalOpacity2,
          color: const Color(0xFFCCDCE9),
        );
      }
    }
  }

  void _drawFogLayer({
    required Canvas canvas,
    required Size size,
    required double fogBottomY,
    required double wispH,
    required double bodyOpacity,
    required Color color,
  }) {
    final bodyBotY = fogBottomY - wispH; // where full opacity begins (above wispH)

    // Draw fully-opaque fog body (from screen top down to bodyBotY)
    if (bodyBotY > 0) {
      canvas.drawRect(
        Rect.fromLTWH(0, 0, size.width, bodyBotY.clamp(0.0, size.height)),
        Paint()..color = color.withOpacity(bodyOpacity),
      );
    }

    // Draw wispy gradient edge (from bodyBotY to fogBottomY)
    final edgeTop = bodyBotY.clamp(0.0, size.height);
    final edgeBot = fogBottomY.clamp(0.0, size.height);

    if (edgeBot > edgeTop) {
      final edgeRect = Rect.fromLTWH(0, edgeTop, size.width, edgeBot - edgeTop);
      final paint = Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            color.withOpacity(bodyOpacity),
            color.withOpacity(bodyOpacity * 0.55),
            color.withOpacity(bodyOpacity * 0.15),
            Colors.transparent,
          ],
          stops: const [0.0, 0.35, 0.72, 1.0],
        ).createShader(edgeRect);

      canvas.drawRect(edgeRect, paint);
    }
  }

  @override
  bool shouldRepaint(_FogPainter old) => old.lift != lift;
}
