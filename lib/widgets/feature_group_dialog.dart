import 'package:flutter/material.dart';

import '../apps/app.dart';
import '../capabilities/dev_visibility.dart';
import 'beta_feature_notice.dart';
import 'feature_icon_tile.dart';

typedef FeatureGroupEntryLongPress =
    void Function(BuildContext context, AppDefinition app);

/// Shows a centered Material 3 dialog presenting selectable child entries of a
/// grouped feature. Returns the selected [AppDefinition], or `null` when
/// dismissed.
Future<AppDefinition?> showFeatureGroupDialog(
  BuildContext context, {
  required AppMetadata groupMetadata,
  required List<AppGroupEntry> entries,
  FeatureGroupEntryLongPress? onLongPress,
}) {
  return showDialog<AppDefinition>(
    context: context,
    builder:
        (_) => FeatureGroupDialog(
          groupMetadata: groupMetadata,
          entries: entries,
          onLongPress: onLongPress,
        ),
  );
}

/// Shared centered Material 3 dialog surface for [AppDefinition.group].
class FeatureGroupDialog extends StatelessWidget {
  const FeatureGroupDialog({
    super.key,
    required this.groupMetadata,
    required this.entries,
    this.onLongPress,
  });

  final AppMetadata groupMetadata;
  final List<AppGroupEntry> entries;
  final FeatureGroupEntryLongPress? onLongPress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 22, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(
                  groupMetadata.name,
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var index = 0; index < entries.length; index++) ...[
                        if (index > 0) const SizedBox(height: 10),
                        _FeatureGroupEntryCard(
                          entry: entries[index],
                          onTap:
                              () =>
                                  Navigator.of(context).pop(entries[index].app),
                          onLongPress:
                              onLongPress == null
                                  ? null
                                  : () =>
                                      onLongPress!(context, entries[index].app),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FeatureGroupEntryCard extends StatelessWidget {
  const _FeatureGroupEntryCard({
    required this.entry,
    required this.onTap,
    this.onLongPress,
  });

  final AppGroupEntry entry;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final metadata = entry.app.metadata;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(featureCatalogCardRadius),
    );
    final label = entry.displayLabel;
    final semanticLabel = switch (metadata.developmentFlag) {
      DevelopmentFlag.dev => '$label，开发功能',
      DevelopmentFlag.beta => '$label，测试中的功能',
      DevelopmentFlag.none => label,
    };

    return Semantics(
      container: true,
      excludeSemantics: true,
      button: true,
      label: semanticLabel,
      hint: onLongPress == null ? null : '长按查看功能详情',
      onTap: onTap,
      onLongPress: onLongPress,
      child: Card(
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        elevation: 0,
        color: colors.surfaceContainer,
        surfaceTintColor: Colors.transparent,
        shape: shape,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          borderRadius: BorderRadius.circular(featureCatalogCardRadius),
          overlayColor: WidgetStateProperty.resolveWith<Color?>((states) {
            if (states.contains(WidgetState.pressed)) {
              return colors.primary.withValues(alpha: 0.12);
            }
            if (states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.focused)) {
              return colors.primary.withValues(alpha: 0.08);
            }
            return Colors.transparent;
          }),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 60),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: colors.secondaryContainer,
                      borderRadius: BorderRadius.circular(
                        featureIconTileRadius,
                      ),
                    ),
                    child: SizedBox(
                      width: featureCatalogIconSize,
                      height: featureCatalogIconSize,
                      child: Icon(
                        metadata.icon,
                        size: 21,
                        color: colors.onSecondaryContainer,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          label,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                            height: 1.25,
                          ),
                        ),
                        if (metadata.requiresDev || metadata.isBeta) ...[
                          const SizedBox(height: 2),
                          Wrap(
                            spacing: 4,
                            runSpacing: 2,
                            children: [
                              if (metadata.requiresDev) const DevBadge(),
                              if (metadata.isBeta) const BetaBadge(),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 20,
                    color: colors.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
