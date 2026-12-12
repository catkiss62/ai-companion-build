import 'package:flutter/material.dart';

/// Shared evening palette for ordinary routes, startup recovery and overlays.
abstract final class CompanionAppTheme {
  static const ink = Color(0xFF15131E);
  static const surface = Color(0xFF1A1825);
  static const card = Color(0xFF211F2D);
  static const elevated = Color(0xFF292437);
  static const accent = Color(0xFFD3B6FF);
  static const title = Color(0xFFF5F1FC);
  static const secondaryText = Color(0xFFC4BED3);
  static const helperText = Color(0xFFADA5C0);
  static const _line = Color(0x20E3D5FF);
  static const _onAccent = Color(0xFF302041);
  static const _selected = Color(0xFF47385F);
  static const _selectedText = Color(0xFFEADAFF);

  static ThemeData dark() {
    final colors =
        ColorScheme.fromSeed(
          brightness: Brightness.dark,
          seedColor: const Color(0xFFB082FF),
        ).copyWith(
          surface: ink,
          surfaceDim: ink,
          surfaceBright: const Color(0xFF353045),
          surfaceContainerLowest: const Color(0xFF110F19),
          surfaceContainerLow: surface,
          surfaceContainer: card,
          surfaceContainerHigh: elevated,
          surfaceContainerHighest: const Color(0xFF393348),
          onSurface: title,
          onSurfaceVariant: secondaryText,
          primary: accent,
          onPrimary: _onAccent,
          primaryContainer: _selected,
          onPrimaryContainer: _selectedText,
          secondary: const Color(0xFFCEBCEA),
          onSecondary: _onAccent,
          secondaryContainer: const Color(0xFF413553),
          onSecondaryContainer: _selectedText,
          outline: const Color(0xFF958BA9),
          outlineVariant: const Color(0xFF484156),
        );
    final base = ThemeData(colorScheme: colors, useMaterial3: true);
    final text = base.textTheme;
    RoundedRectangleBorder rounded(double r, {Color? border}) =>
        RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(r),
          side: border == null ? BorderSide.none : BorderSide(color: border),
        );
    OutlineInputBorder field(Color color, [double width = 1]) =>
        OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: color, width: width),
        );
    const label = TextStyle(fontSize: 14, fontWeight: FontWeight.w600);
    const dialogTitle = TextStyle(
      fontSize: 19,
      height: 1.38,
      fontWeight: FontWeight.w600,
      color: title,
    );
    return base.copyWith(
      scaffoldBackgroundColor: ink,
      canvasColor: surface,
      dividerTheme: const DividerThemeData(
        color: _line,
        thickness: 1,
        space: 16,
      ),
      textTheme: text.copyWith(
        headlineSmall: text.headlineSmall?.copyWith(
          fontWeight: FontWeight.w600,
        ),
        titleLarge: text.titleLarge?.copyWith(
          fontSize: 20,
          fontWeight: FontWeight.w600,
        ),
        titleMedium: text.titleMedium?.copyWith(fontWeight: FontWeight.w600),
        bodyLarge: text.bodyLarge?.copyWith(color: title),
        bodyMedium: text.bodyMedium?.copyWith(color: secondaryText),
        bodySmall: text.bodySmall?.copyWith(color: helperText),
      ),
      appBarTheme: const AppBarThemeData(
        backgroundColor: ink,
        foregroundColor: title,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleSpacing: 14,
        titleTextStyle: TextStyle(
          fontSize: 18,
          fontWeight: FontWeight.w600,
          color: title,
        ),
        actionsIconTheme: IconThemeData(size: 22, color: Color(0xFFE3D9F2)),
      ),
      cardTheme: CardThemeData(
        color: card,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: const EdgeInsets.symmetric(vertical: 5),
        shape: rounded(18),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: elevated,
        surfaceTintColor: Colors.transparent,
        elevation: 6,
        shadowColor: Colors.black45,
        shape: rounded(23, border: _line),
        titleTextStyle: dialogTitle,
        contentTextStyle: text.bodyMedium?.copyWith(
          height: 1.52,
          color: secondaryText,
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: card,
        modalBackgroundColor: card,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
        dragHandleColor: const Color(0x70E8DFFF),
        dragHandleSize: const Size(36, 4),
        clipBehavior: Clip.antiAlias,
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: elevated,
        surfaceTintColor: Colors.transparent,
        elevation: 5,
        shape: rounded(16, border: _line),
        textStyle: text.bodyMedium?.copyWith(color: title),
      ),
      menuTheme: MenuThemeData(
        style: MenuStyle(
          backgroundColor: const WidgetStatePropertyAll(elevated),
          shape: WidgetStatePropertyAll(rounded(16, border: _line)),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: const Color(0xFF3C354E),
        actionTextColor: const Color(0xFFE2CAFF),
        closeIconColor: title,
        contentTextStyle: text.bodyMedium?.copyWith(color: title),
        shape: rounded(15),
        behavior: SnackBarBehavior.floating,
        elevation: 3,
      ),
      listTileTheme: base.listTileTheme.copyWith(
        titleTextStyle: text.titleMedium?.copyWith(
          color: title,
          fontWeight: FontWeight.w500,
          fontSize: 15,
        ),
        subtitleTextStyle: text.bodyMedium?.copyWith(
          color: helperText,
          fontSize: 13,
          height: 1.45,
        ),
        iconColor: const Color(0xFFCDB5ED),
        horizontalTitleGap: 12,
        minLeadingWidth: 22,
        shape: rounded(14),
      ),
      inputDecorationTheme: base.inputDecorationTheme.copyWith(
        filled: true,
        fillColor: const Color(0x0BF6EFFF),
        border: field(_line),
        enabledBorder: field(const Color(0x38D7B9FF)),
        focusedBorder: field(accent, 1.4),
        disabledBorder: field(_line),
        errorBorder: field(colors.error),
        focusedErrorBorder: field(colors.error, 1.4),
        helperStyle: text.bodySmall?.copyWith(color: helperText),
        hintStyle: text.bodyMedium?.copyWith(color: helperText),
        labelStyle: text.bodyMedium?.copyWith(color: secondaryText),
        floatingLabelStyle: const TextStyle(color: accent),
      ),
      textSelectionTheme: const TextSelectionThemeData(
        cursorColor: accent,
        selectionColor: Color(0x566E539A),
        selectionHandleColor: accent,
      ),
      navigationBarTheme: NavigationBarThemeData(
        height: 68,
        elevation: 0,
        shadowColor: Colors.transparent,
        backgroundColor: const Color(0xFF191722),
        surfaceTintColor: Colors.transparent,
        indicatorColor: _selected,
        indicatorShape: const StadiumBorder(
          side: BorderSide(color: Color(0x45D4B5FF)),
        ),
        labelTextStyle: WidgetStateProperty.resolveWith(
          (states) => TextStyle(
            color: states.contains(WidgetState.selected)
                ? _selectedText
                : helperText,
            fontWeight: states.contains(WidgetState.selected)
                ? FontWeight.w600
                : FontWeight.w400,
            fontSize: 12,
          ),
        ),
        iconTheme: WidgetStateProperty.resolveWith(
          (states) => IconThemeData(
            color: states.contains(WidgetState.selected)
                ? _selectedText
                : helperText,
            size: 21,
          ),
        ),
      ),
      tabBarTheme: const TabBarThemeData(
        labelColor: _selectedText,
        unselectedLabelColor: helperText,
        indicatorColor: accent,
        dividerColor: _line,
        labelStyle: label,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          textStyle: label,
          shape: const StadiumBorder(),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          textStyle: label,
          shape: const StadiumBorder(),
          side: const BorderSide(color: Color(0x70C5A5F1)),
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: SegmentedButton.styleFrom(
          selectedBackgroundColor: _selected,
          selectedForegroundColor: _selectedText,
          side: const BorderSide(color: Color(0x52CAB3F4)),
          shape: rounded(14),
          textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
        ),
      ),
      chipTheme: base.chipTheme.copyWith(
        backgroundColor: card,
        selectedColor: _selected,
        side: const BorderSide(color: _line),
        shape: rounded(13),
        checkmarkColor: _selectedText,
      ),
      progressIndicatorTheme: const ProgressIndicatorThemeData(
        color: accent,
        linearTrackColor: Color(0x36C6B5E3),
        borderRadius: BorderRadius.all(Radius.circular(5)),
      ),
      expansionTileTheme: const ExpansionTileThemeData(
        iconColor: accent,
        collapsedIconColor: helperText,
        textColor: _selectedText,
        collapsedTextColor: title,
        shape: Border(),
        collapsedShape: Border(),
      ),
    );
  }
}
