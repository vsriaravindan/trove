import 'package:material_ui/material_ui.dart';

/// Trove's visual language.
///
/// Goals, in order: calm, readable, fast to scan, and quiet enough that the
/// content is the loud part. A single accent gradient (violet → orchid) marks
/// anything the user created; everything else is neutral.
///
/// Light and dark are designed separately rather than being an inversion: dark
/// mode uses a warm charcoal instead of pure black so photos do not glare, and
/// light mode uses a warm paper white instead of #FFF so long notes are easier
/// on the eyes.
class TroveTheme {
  const TroveTheme._();

  static const Color seed = Color(0xFF7C5CFF);
  static const Color accent = Color(0xFF7C5CFF);
  static const Color accentAlt = Color(0xFFC86BFF);

  static const double radiusSmall = 10;
  static const double radiusMedium = 16;
  static const double radiusLarge = 22;
  static const double radiusBubble = 18;

  static const List<Color> bubbleGradientDark = <Color>[Color(0xFF5B45D6), Color(0xFF7C5CFF)];
  static const List<Color> bubbleGradientLight = <Color>[Color(0xFF6E4FF6), Color(0xFF8A6BFF)];

  static ThemeData dark() => _base(_darkScheme, brightnessDark: true);
  static ThemeData light() => _base(_lightScheme, brightnessDark: false);

  static const ColorScheme _darkScheme = ColorScheme(
    brightness: Brightness.dark,
    primary: Color(0xFFB9A7FF),
    onPrimary: Color(0xFF20124F),
    primaryContainer: Color(0xFF3A2B7A),
    onPrimaryContainer: Color(0xFFE9E2FF),
    secondary: Color(0xFFE7B7FF),
    onSecondary: Color(0xFF3A1147),
    secondaryContainer: Color(0xFF4A2358),
    onSecondaryContainer: Color(0xFFFAD9FF),
    tertiary: Color(0xFF9FD8C8),
    onTertiary: Color(0xFF04372C),
    error: Color(0xFFFFB4AB),
    onError: Color(0xFF690005),
    errorContainer: Color(0xFF93000A),
    onErrorContainer: Color(0xFFFFDAD6),
    surface: Color(0xFF101116),
    onSurface: Color(0xFFE7E5EC),
    onSurfaceVariant: Color(0xFFA9A5B6),
    surfaceContainerLowest: Color(0xFF0B0C10),
    surfaceContainerLow: Color(0xFF15161C),
    surfaceContainer: Color(0xFF1A1B22),
    surfaceContainerHigh: Color(0xFF20222A),
    surfaceContainerHighest: Color(0xFF272933),
    outline: Color(0xFF4A4B57),
    outlineVariant: Color(0xFF2C2E38),
    shadow: Color(0xFF000000),
    scrim: Color(0xFF000000),
    inverseSurface: Color(0xFFE7E5EC),
    onInverseSurface: Color(0xFF1A1B22),
    inversePrimary: Color(0xFF5B45D6),
    surfaceTint: Color(0xFFB9A7FF),
  );

  static const ColorScheme _lightScheme = ColorScheme(
    brightness: Brightness.light,
    primary: Color(0xFF5B45D6),
    onPrimary: Color(0xFFFFFFFF),
    primaryContainer: Color(0xFFE7E0FF),
    onPrimaryContainer: Color(0xFF1B0B5B),
    secondary: Color(0xFF8E3FA8),
    onSecondary: Color(0xFFFFFFFF),
    secondaryContainer: Color(0xFFFAD9FF),
    onSecondaryContainer: Color(0xFF3A1147),
    tertiary: Color(0xFF1F6B5C),
    onTertiary: Color(0xFFFFFFFF),
    error: Color(0xFFB3261E),
    onError: Color(0xFFFFFFFF),
    errorContainer: Color(0xFFF9DEDC),
    onErrorContainer: Color(0xFF410E0B),
    surface: Color(0xFFFBFAF7),
    onSurface: Color(0xFF1B1B21),
    onSurfaceVariant: Color(0xFF5F5B6C),
    surfaceContainerLowest: Color(0xFFFFFFFF),
    surfaceContainerLow: Color(0xFFF5F3EF),
    surfaceContainer: Color(0xFFEFEDE8),
    surfaceContainerHigh: Color(0xFFE9E6E0),
    surfaceContainerHighest: Color(0xFFE2DFD8),
    outline: Color(0xFF8B8794),
    outlineVariant: Color(0xFFD8D4CC),
    shadow: Color(0xFF000000),
    scrim: Color(0xFF000000),
    inverseSurface: Color(0xFF1B1B21),
    onInverseSurface: Color(0xFFFBFAF7),
    inversePrimary: Color(0xFFB9A7FF),
    surfaceTint: Color(0xFF5B45D6),
  );

  static ThemeData _base(ColorScheme scheme, {required bool brightnessDark}) {
    final TextTheme base = brightnessDark ? Typography.material2021().white : Typography.material2021().black;
    final TextTheme text = base.copyWith(
      displaySmall: base.displaySmall?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.6),
      headlineMedium: base.headlineMedium?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.4),
      headlineSmall: base.headlineSmall?.copyWith(fontWeight: FontWeight.w600, letterSpacing: -0.2),
      titleLarge: base.titleLarge?.copyWith(fontWeight: FontWeight.w600, letterSpacing: -0.2),
      titleMedium: base.titleMedium?.copyWith(fontWeight: FontWeight.w600),
      titleSmall: base.titleSmall?.copyWith(fontWeight: FontWeight.w600),
      bodyLarge: base.bodyLarge?.copyWith(height: 1.35),
      bodyMedium: base.bodyMedium?.copyWith(height: 1.35),
      labelLarge: base.labelLarge?.copyWith(fontWeight: FontWeight.w600),
    );

    return ThemeData(
      useMaterial3: true,
      fontFamily: 'Inter',
      fontFamilyFallback: const <String>['Noto Sans', 'Noto Sans Devanagari', 'Roboto', 'Segoe UI'],
      colorScheme: scheme,
      textTheme: text,
      scaffoldBackgroundColor: scheme.surface,
      canvasColor: scheme.surface,
      splashFactory: InkSparkle.splashFactory,
      visualDensity: VisualDensity.standard,
      appBarTheme: AppBarTheme(
        backgroundColor: scheme.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: text.titleLarge?.copyWith(color: scheme.onSurface),
        iconTheme: IconThemeData(color: scheme.onSurfaceVariant),
      ),
      dividerTheme: DividerThemeData(color: scheme.outlineVariant.withValues(alpha: 0.5), thickness: 1, space: 1),
      cardTheme: CardThemeData(
        color: scheme.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(radiusMedium)),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: scheme.surfaceContainerHigh,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(radiusLarge)),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: scheme.surfaceContainerHigh,
        surfaceTintColor: Colors.transparent,
        modalBarrierColor: scheme.scrim.withValues(alpha: 0.55),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(radiusLarge)),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: scheme.inverseSurface,
        contentTextStyle: TextStyle(color: scheme.onInverseSurface),
        actionTextColor: scheme.inversePrimary,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(radiusSmall)),
        insetPadding: const EdgeInsets.all(16),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        textStyle: text.bodySmall?.copyWith(color: scheme.onSurface),
        waitDuration: const Duration(milliseconds: 500),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: scheme.surfaceContainerHigh,
        hintStyle: TextStyle(color: scheme.onSurfaceVariant),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusMedium),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusMedium),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(radiusMedium),
          borderSide: BorderSide(color: scheme.primary, width: 1.4),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: scheme.primary,
          foregroundColor: scheme.onPrimary,
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(radiusMedium)),
          textStyle: text.labelLarge,
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: scheme.primary,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(radiusSmall)),
          textStyle: text.labelLarge,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: scheme.onSurface,
          side: BorderSide(color: scheme.outlineVariant),
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(radiusMedium)),
          textStyle: text.labelLarge,
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: scheme.surfaceContainerHigh,
        side: BorderSide.none,
        labelStyle: text.labelMedium,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
      ),
      listTileTheme: ListTileThemeData(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
        iconColor: scheme.onSurfaceVariant,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(radiusMedium)),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((Set<WidgetState> states) {
          if (states.contains(WidgetState.selected)) {
            return scheme.onPrimary;
          }
          return scheme.outline;
        }),
        trackColor: WidgetStateProperty.resolveWith((Set<WidgetState> states) {
          if (states.contains(WidgetState.selected)) {
            return scheme.primary;
          }
          return scheme.surfaceContainerHighest;
        }),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(color: scheme.primary),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: scheme.primary,
        selectionColor: scheme.primary.withValues(alpha: 0.30),
        selectionHandleColor: scheme.primary,
      ),
    );
  }

  /// The accent gradient used for outgoing bubbles and primary actions.
  static LinearGradient bubbleGradient(Brightness brightness) {
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: brightness == Brightness.dark ? bubbleGradientDark : bubbleGradientLight,
    );
  }

  /// Palette for collection icons; keys are stored in the database so the
  /// same collection looks the same on every device.
  static const Map<String, Color> collectionColors = <String, Color>{
    'violet': Color(0xFF7C5CFF),
    'magenta': Color(0xFFE060B8),
    'rose': Color(0xFFF2557C),
    'amber': Color(0xFFE9A23B),
    'lime': Color(0xFF8CC43B),
    'teal': Color(0xFF2FB3A0),
    'sky': Color(0xFF3FA2E8),
    'slate': Color(0xFF8B90A3),
  };

  static Color collectionColor(String? key, ColorScheme scheme) {
    if (key == null) {
      return scheme.primary;
    }
    return collectionColors[key] ?? scheme.primary;
  }
}
