import 'package:flutter/material.dart';

import '../theme/generated/tokens.g.dart';
import '../theme/palette.dart';

/// Compact ZCode-style toggle switch (36x20).
///
/// Avoids Material 3's oversized high-contrast white pill in dark mode:
/// - Off: low-contrast muted track + subtle neutral thumb
/// - On: soft translucent green track + crisp green thumb
/// - Both light and dark themes derive from [HbPalette].
class HbSwitch extends StatefulWidget {
  const HbSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    this.semanticLabel,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? semanticLabel;

  @override
  State<HbSwitch> createState() => _HbSwitchState();
}

class _HbSwitchState extends State<HbSwitch> {
  bool _hovered = false;

  bool get _enabled => widget.onChanged != null;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final on = widget.value;
    final width = TokSwitch.width;
    final height = TokSwitch.height;
    final thumb = TokSwitch.thumbSize;
    final pad = (height - thumb) / 2;

    final Color trackColor = on
        ? c.okBg
        : (c.isDark
              ? (_hovered ? c.menuHover : c.surfaceHover)
              : (_hovered ? c.borderHover : c.border));
    final Color borderColor = on
        ? c.ok.withValues(alpha: c.isDark ? 0.50 : 0.40)
        : (c.isDark ? c.borderHover : c.border);
    final Color thumbColor = on ? c.ok : (c.isDark ? c.textSecondary : c.panel);

    final control = MouseRegion(
      cursor: _enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) {
        if (_enabled) setState(() => _hovered = true);
      },
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _enabled ? () => widget.onChanged!(!on) : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOut,
            width: width,
            height: height,
            padding: EdgeInsets.all(pad - 1),
            decoration: BoxDecoration(
              color: trackColor,
              borderRadius: BorderRadius.circular(height / 2),
              border: Border.all(color: borderColor, width: 1),
            ),
            child: AnimatedAlign(
              duration: const Duration(milliseconds: 140),
              curve: Curves.easeOut,
              alignment: on ? Alignment.centerRight : Alignment.centerLeft,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                curve: Curves.easeOut,
                width: thumb,
                height: thumb,
                decoration: BoxDecoration(
                  color: thumbColor,
                  shape: BoxShape.circle,
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final wrapped = _enabled
        ? control
        : Opacity(opacity: TokSwitch.disabledOpacity, child: control);

    return Semantics(
      toggled: on,
      enabled: _enabled,
      label: widget.semanticLabel,
      child: wrapped,
    );
  }
}
