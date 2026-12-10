import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../painters/painters.dart';

Widget mapActionBtn({
  required IconData icon,
  required String label,
  required Color color,
  required bool active,
  required VoidCallback onTap,
  VoidCallback? onLongPress,
  bool loading = false,
  Widget? customIcon,
}) => _MapActionBtn(
  icon: icon, label: label, color: color, active: active,
  onTap: onTap, onLongPress: onLongPress, loading: loading, customIcon: customIcon,
);

class _MapActionBtn extends StatefulWidget {
  final IconData icon;
  final String label;
  final Color color;
  final bool active;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final bool loading;
  final Widget? customIcon;

  const _MapActionBtn({
    required this.icon, required this.label, required this.color,
    required this.active, required this.onTap,
    this.onLongPress, this.loading = false, this.customIcon,
  });

  @override
  State<_MapActionBtn> createState() => _MapActionBtnState();
}

class _MapActionBtnState extends State<_MapActionBtn>
    with SingleTickerProviderStateMixin {
  late AnimationController _pulse;
  late Animation<double> _glow;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    );
    _glow = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _pulse, curve: Curves.easeInOut),
    );
    if (widget.active) _pulse.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(_MapActionBtn old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) {
      _pulse.repeat(reverse: true);
    } else if (!widget.active && old.active) {
      _pulse.stop();
      _pulse.value = 0;
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: () {
        HapticFeedback.lightImpact();
        widget.onTap();
      },
      onLongPress: widget.onLongPress == null ? null : () {
        HapticFeedback.mediumImpact();
        widget.onLongPress!();
      },
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedBuilder(
            animation: _glow,
            builder: (_, child) => Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: widget.active
                    ? widget.color.withOpacity(0.25)
                    : const Color(0xFF2D2D2D),
                borderRadius: BorderRadius.circular(21),
                border: Border.all(
                  color: widget.active ? widget.color : widget.color.withOpacity(0.4),
                  width: widget.active ? 2 : 1,
                ),
                boxShadow: [
                  BoxShadow(color: Colors.black.withOpacity(0.4), blurRadius: 6),
                  if (widget.active)
                    BoxShadow(
                      color: widget.color.withOpacity(0.3 + _glow.value * 0.4),
                      blurRadius: 8 + _glow.value * 10,
                      spreadRadius: _glow.value * 3,
                    ),
                ],
              ),
              child: child,
            ),
            child: widget.loading
                ? Center(child: SizedBox(width: 20, height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2.5, color: widget.color)))
                : widget.customIcon != null
                    ? Center(child: widget.customIcon)
                    : Icon(widget.icon,
                        color: widget.active ? widget.color : widget.color.withOpacity(0.8),
                        size: 20),
          ),
          const SizedBox(height: 4),
          Text(widget.label,
              style: TextStyle(
                  color: widget.active ? widget.color : Colors.white54,
                  fontSize: 10)),
        ],
      ),
    );
  }
}

Widget mapIconBtn(
  IconData icon,
  VoidCallback onTap, {
  bool active = false,
  bool loading = false,
  Color activeColor = const Color(0xFF4A90E2),
}) {
  return GestureDetector(
    onTap: onTap,
    child: Container(
      width: 42, height: 36,
      color: Colors.transparent,
      child: Center(
        child: loading
            ? const SizedBox(width: 18, height: 18,
                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white54))
            : Icon(icon, color: active ? activeColor : Colors.white70, size: 20),
      ),
    ),
  );
}

Widget mapDividerV() => Container(width: 1, height: 20, color: Colors.white24);

Widget obsIcon(String note, {double size = 26}) {
  Widget img(String asset) => Image.asset(
    asset,
    width: size,
    height: size,
    fit: BoxFit.contain,
  );
  Widget cp(CustomPainter p) => SizedBox(width: size, height: size, child: CustomPaint(painter: p));
  if (note.contains('Frottage')) return img('assets/icons/frottage.png');
  if (note.contains('Traces'))   return img('assets/icons/traces.png');
  if (note.contains('Souille'))  return img('assets/icons/souille.png');
  if (note.contains('Caméra'))   return img('assets/icons/camera.png');
  if (note.contains('Crottes'))  return img('assets/icons/crottes.png');
  if (note.contains('Cache'))    return img('assets/icons/cache.png');
  if (note.contains('Broutage')) return img('assets/icons/broutage.png');
  if (note.contains('Orignal'))  return img('assets/icons/orignal.png');
  if (note.contains('Camion'))   return img('assets/icons/camion.png');
  if (note.contains('Saline'))   return img('assets/icons/saline.png');
  if (note.contains('Chalet'))   return img('assets/icons/chalet.png');
  final emoji = note.split(' ').first;
  return Text(emoji, style: TextStyle(fontSize: size * 0.76, height: 1));
}
