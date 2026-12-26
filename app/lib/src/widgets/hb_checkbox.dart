import 'package:flutter/material.dart';

import '../theme/generated/tokens.g.dart';
import '../theme/palette.dart';

/// Compact ZCode-style checkbox (18x18, 5px radius).
///
/// Checked state uses soft green translucent fill + green border + green check
/// instead of a harsh solid white square in dark mode.
class HbCheckbox extends StatefulWidget {
  const HbCheckbox({
    super.key,
    required this.value,
    required this.onChanged,
    this.semanticLabel,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? semanticLabel;

  @override
  State<HbCheckbox> createState() => _HbCheckboxState();
}

class _HbCheckboxState extends State<HbCheckbox> {
  bool _hovered = false;

  bool get _enabled => widget.onChanged != null;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final checked = widget.value;
    final size = TokCheckbox.size;
    final radius = TokCheckbox.radius;

    final Color fillColor = checked
        ? c.okBg
        : (c.isDark
              ? (_hovered ? c.surfaceHover : c.surface)
              : (_hovered ? c.hover : c.input));
    final Color borderColor = checked
        ? c.ok.withValues(alpha: c.isDark ? 0.65 : 0.55)
        : (_hovered ? c.borderHover : c.borderHover);

    final box = MouseRegion(
      cursor: _enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) {
        if (_enabled) setState(() => _hovered = true);
      },
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _enabled ? () => widget.onChanged!(!checked) : null,
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            curve: Curves.easeOut,
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: fillColor,
              borderRadius: BorderRadius.circular(radius),
              border: Border.all(color: borderColor, width: 1.2),
            ),
            alignment: Alignment.center,
            child: checked
                ? Icon(Icons.check_rounded, size: size - 4, color: c.ok)
                : null,
          ),
        ),
      ),
    );

    final wrapped = _enabled
        ? box
        : Opacity(opacity: TokSwitch.disabledOpacity, child: box);

    return Semantics(
      checked: checked,
      enabled: _enabled,
      label: widget.semanticLabel,
      child: wrapped,
    );
  }
}
