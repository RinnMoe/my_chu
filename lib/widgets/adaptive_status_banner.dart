import 'package:flutter/material.dart';

import '../capabilities/east8_time.dart';

/// Inline status banner for cached data, partial failures and recoverable
/// load errors. It receives display-ready strings only, never platform error
/// types, so different features can share the same presentation.
class AdaptiveStatusBanner extends StatelessWidget {
  const AdaptiveStatusBanner({
    super.key,
    this.errorMessage,
    this.warnings = const [],
    this.timestamp,
    this.timestampLabel = '缓存于',
    this.onRetry,
    this.retryLabel = '重试',
  });

  final String? errorMessage;
  final List<String> warnings;
  final DateTime? timestamp;
  final String timestampLabel;
  final VoidCallback? onRetry;
  final String retryLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final hasError = errorMessage != null;
    final hasWarnings = warnings.isNotEmpty;
    final parts = <String>[
      if (errorMessage != null) errorMessage!,
      if (hasWarnings) warnings.join('；'),
      if (timestamp != null)
        '$timestampLabel ${formatEast8DateTime(timestamp!)}',
    ];
    if (parts.isEmpty) return const SizedBox.shrink();

    final backgroundColor =
        hasError
            ? colors.errorContainer
            : hasWarnings
            ? colors.tertiaryContainer
            : colors.surfaceContainerHighest;
    final foregroundColor =
        hasError
            ? colors.onErrorContainer
            : hasWarnings
            ? colors.onTertiaryContainer
            : colors.onSurfaceVariant;
    final icon =
        hasError
            ? Icons.info_outline
            : hasWarnings
            ? Icons.warning_amber_outlined
            : Icons.history;

    return Semantics(
      liveRegion: hasError,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: backgroundColor,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Icon(icon, size: 18, color: foregroundColor),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                parts.join(' · '),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: foregroundColor,
                ),
              ),
            ),
            if (onRetry != null)
              TextButton(onPressed: onRetry, child: Text(retryLabel)),
          ],
        ),
      ),
    );
  }
}
