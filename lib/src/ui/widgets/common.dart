import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../core/notifier.dart';

/// Adapter that lets Flutter rebuild on [TroveNotifier] changes while the core
/// stays free of Flutter imports.
class NotifierBuilder<T> extends StatefulWidget {
  const NotifierBuilder({
    super.key,
    required this.notifier,
    required this.builder,
  });

  final TroveNotifier<T> notifier;
  final Widget Function(BuildContext context, T value) builder;

  @override
  State<NotifierBuilder<T>> createState() => _NotifierBuilderState<T>();
}

class _NotifierBuilderState<T> extends State<NotifierBuilder<T>> {
  late VoidCallback _listener;

  @override
  void initState() {
    super.initState();
    _listener = _onChanged;
    widget.notifier.addListener(_listener);
  }

  void _onChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(covariant NotifierBuilder<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.notifier != widget.notifier) {
      oldWidget.notifier.removeListener(_listener);
      widget.notifier.addListener(_listener);
    }
  }

  @override
  void dispose() {
    widget.notifier.removeListener(_listener);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, widget.notifier.value);
}

/// A soft hover/press scale used on desktop to make tiles feel alive without
/// being distracting on mobile.
class PressableScale extends StatefulWidget {
  const PressableScale({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.scale = 0.97,
    this.hoverScale = 1.01,
    this.enabled = true,
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final double scale;
  final double hoverScale;
  final bool enabled;

  @override
  State<PressableScale> createState() => _PressableScaleState();
}

class _PressableScaleState extends State<PressableScale> {
  bool _down = false;
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final bool canHover = MediaQuery.of(context).size.width >= 700;
    final double target = !widget.enabled
        ? 1
        : _down
            ? widget.scale
            : (_hover && canHover ? widget.hoverScale : 1);
    return MouseRegion(
      cursor: widget.onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTapDown: widget.enabled ? (_) => setState(() => _down = true) : null,
        onTapCancel: widget.enabled ? () => setState(() => _down = false) : null,
        onTapUp: widget.enabled ? (_) => setState(() => _down = false) : null,
        onTap: widget.enabled ? widget.onTap : null,
        onLongPress: widget.enabled ? widget.onLongPress : null,
        child: AnimatedScale(
          scale: target,
          duration: const Duration(milliseconds: 130),
          curve: Curves.easeOutCubic,
          child: widget.child,
        ),
      ),
    );
  }
}

/// The Trove mark: an open chest lid formed by two arcs with a spark.
///
/// Drawn rather than shipped as an asset so it stays crisp at any size and can
/// be tinted by the current theme.
class TroveMark extends StatelessWidget {
  const TroveMark({super.key, this.size = 48, this.gradient});

  final double size;
  final Gradient? gradient;

  @override
  Widget build(BuildContext context) {
    final Gradient paintGradient = gradient ??
        const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[Color(0xFF8F6BFF), Color(0xFFC86BFF)],
        );
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _TroveMarkPainter(gradient: paintGradient)),
    );
  }
}

class _TroveMarkPainter extends CustomPainter {
  const _TroveMarkPainter({required this.gradient});

  final Gradient gradient;

  @override
  void paint(Canvas canvas, Size size) {
    final Rect rect = Offset.zero & size;
    final Paint paint = Paint()
      ..shader = gradient.createShader(rect)
      ..style = PaintingStyle.fill;

    final double s = size.width;
    final RRect body = RRect.fromRectAndRadius(
      Rect.fromLTWH(s * 0.14, s * 0.46, s * 0.72, s * 0.40),
      Radius.circular(s * 0.12),
    );
    canvas.drawRRect(body, paint);

    // Lid: a half-round band sitting on the chest.
    final Path lid = Path()
      ..moveTo(s * 0.14, s * 0.46)
      ..cubicTo(s * 0.14, s * 0.16, s * 0.86, s * 0.16, s * 0.86, s * 0.46)
      ..close();
    canvas.drawPath(lid, paint..color = Colors.white.withValues(alpha: 0.22));

    // Keyhole / spark.
    final Paint spark = Paint()
      ..shader = gradient.createShader(rect)
      ..style = PaintingStyle.fill;
    final Path diamond = Path()
      ..moveTo(s * 0.5, s * 0.30)
      ..lineTo(s * 0.58, s * 0.40)
      ..lineTo(s * 0.5, s * 0.50)
      ..lineTo(s * 0.42, s * 0.40)
      ..close();
    canvas.drawPath(diamond, spark..color = Colors.white.withValues(alpha: 0.92));
    canvas.drawCircle(Offset(s * 0.5, s * 0.66), s * 0.055, Paint()..color = Colors.white.withValues(alpha: 0.85));
  }

  @override
  bool shouldRepaint(covariant _TroveMarkPainter oldDelegate) => oldDelegate.gradient != gradient;
}

/// Emoji in a gradient disc, used for collections.
class CollectionAvatar extends StatelessWidget {
  const CollectionAvatar({
    super.key,
    required this.emoji,
    required this.color,
    this.size = 46,
    this.selected = false,
  });

  final String? emoji;
  final Color color;
  final double size;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(size * 0.32),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            Color.lerp(color, Colors.white, 0.18)!,
            Color.lerp(color, Colors.black, 0.18)!,
          ],
        ),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: color.withValues(alpha: selected ? 0.55 : 0.25),
            blurRadius: selected ? 18 : 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      alignment: Alignment.center,
      child: Text(
        (emoji == null || emoji!.isEmpty) ? '📁' : emoji!,
        style: TextStyle(fontSize: size * 0.44, height: 1, color: scheme.onPrimary),
      ),
    );
  }
}

/// Friendly empty state with an optional action.
class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.action,
    this.compact = false,
  });

  final IconData icon;
  final String title;
  final String message;
  final Widget? action;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final TextTheme text = Theme.of(context).textTheme;
    return Center(
      child: Padding(
        padding: EdgeInsets.all(compact ? 20 : 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: compact ? 56 : 76,
              height: compact ? 56 : 76,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: <Color>[
                    scheme.primary.withValues(alpha: 0.28),
                    scheme.secondary.withValues(alpha: 0.12),
                  ],
                ),
              ),
              child: Icon(icon, size: compact ? 26 : 34, color: scheme.primary),
            ),
            const SizedBox(height: 18),
            Text(title, style: text.titleMedium, textAlign: TextAlign.center),
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: Text(
                message,
                style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
                textAlign: TextAlign.center,
              ),
            ),
            if (action != null) ...<Widget>[const SizedBox(height: 20), action!],
          ],
        ),
      ),
    );
  }
}

/// Small status dot used for peers.
class StatusDot extends StatelessWidget {
  const StatusDot({super.key, required this.connected, this.size = 8});

  final bool connected;
  final double size;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: connected ? const Color(0xFF3ED598) : scheme.outline,
        boxShadow: connected
            ? <BoxShadow>[
                BoxShadow(color: const Color(0xFF3ED598).withValues(alpha: 0.6), blurRadius: 6),
              ]
            : null,
      ),
    );
  }
}

/// Section label used across settings.
class SectionLabel extends StatelessWidget {
  const SectionLabel(this.text, {super.key, this.trailing});

  final String text;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 22, 20, 8),
      child: Row(
        children: <Widget>[
          Text(
            text.toUpperCase(),
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  letterSpacing: 1.1,
                  fontWeight: FontWeight.w700,
                ),
          ),
          const Spacer(),
          if (trailing != null) trailing!,
        ],
      ),
    );
  }
}

/// A rounded container used for settings groups and cards.
class TroveCard extends StatelessWidget {
  const TroveCard({super.key, required this.child, this.padding = const EdgeInsets.all(4), this.color});

  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 14),
      padding: padding,
      decoration: BoxDecoration(
        color: color ?? scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: child,
    );
  }
}

/// Animated pulsing dot used while syncing.
class SyncPulse extends StatefulWidget {
  const SyncPulse({super.key, this.color, this.size = 8});

  final Color? color;
  final double size;

  @override
  State<SyncPulse> createState() => _SyncPulseState();
}

class _SyncPulseState extends State<SyncPulse> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Color color = widget.color ?? const Color(0xFF3ED598);
    return AnimatedBuilder(
      animation: _controller,
      builder: (BuildContext context, Widget? child) {
        final double t = _controller.value;
        final double alpha = 0.35 + 0.65 * (0.5 + 0.5 * math.sin(t * 2 * math.pi));
        return Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: color.withValues(alpha: alpha),
          ),
        );
      },
    );
  }
}
