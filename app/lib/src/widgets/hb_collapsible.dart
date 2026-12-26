import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/palette.dart';

/// Unified collapsible settings card shared by Receiver and Sender pages.
///
/// Collapsed state renders a single compact header row with a concise summary
/// (e.g. `Auto 20 ms · Default group`) so running pages stay clean and focused.
class HbCollapsibleSection extends StatelessWidget {
  const HbCollapsibleSection({
    super.key,
    this.headerKey,
    required this.title,
    required this.summary,
    required this.expanded,
    required this.onToggle,
    required this.children,
    this.description,
    this.trailingAction,
  });

  final Key? headerKey;
  final String title;
  final String summary;
  final String? description;
  final bool expanded;
  final VoidCallback onToggle;
  final List<Widget> children;

  /// Optional compact action widget placed inside the header before the chevron.
  final Widget? trailingAction;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    final radius = BorderRadius.circular(TokCard.radius);

    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: radius,
        border: Border.all(color: c.border, width: TokCard.borderWidth),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Material(
            color: Colors.transparent,
            child: InkWell(
              key: headerKey,
              onTap: onToggle,
              hoverColor: c.hover,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: TokSettings.rowPadX,
                  vertical: TokSettings.rowPadY,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            title,
                            style: TextStyle(
                              fontSize: TokText.titleSmall,
                              letterSpacing: AppTheme.trackingFor(
                                TokText.titleSmall,
                              ),
                              fontWeight: AppTheme.weightStrong,
                              fontFamily: AppTheme.fontFamilyStrong,
                              color: c.foreground,
                              height: 1.25,
                            ),
                          ),
                          if (!expanded && summary.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 3),
                              child: Text(
                                summary,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(color: c.textSecondary),
                              ),
                            ),
                          if (expanded &&
                              description != null &&
                              description!.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(top: 3),
                              child: Text(
                                description!,
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(color: c.textSecondary),
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (trailingAction != null) ...[
                      const SizedBox(width: Dimens.sm),
                      trailingAction!,
                    ],
                    const SizedBox(width: Dimens.sm),
                    AnimatedRotation(
                      turns: expanded ? 0.5 : 0.0,
                      duration: const Duration(milliseconds: 160),
                      curve: Curves.easeOut,
                      child: Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 18,
                        color: c.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (expanded)
            DecoratedBox(
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: c.border, width: 1)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: children,
              ),
            ),
        ],
      ),
    );
  }
}
