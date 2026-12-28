import 'package:cashiera/core/design_system/tokens.dart';
import 'package:cashiera/core/l10n/l10n.dart';
import 'package:flutter/material.dart';

/// Header indicator: Online/Offline plus the number of queue items not yet
/// confirmed by the server (PENDING + SYNCING + FAILED).
class SyncStatusChip extends StatelessWidget {
  const new({
    required this.online,
    required this.pending,
    this.short = false,
    this.onTap,
    super.key,
  });

  final bool online;
  final int pending;

  /// Show the dot and the number only; the label stays for screen readers.
  final bool short;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final color = !online
        ? AppColors.error
        : pending > 0
        ? AppColors.warning
        : AppColors.success;
    final label = [
      if (online) l10n.statusOnline else l10n.statusOffline,
      if (pending > 0) l10n.statusPending(pending),
    ].join(' · ');

    return Semantics(
      button: onTap != null,
      label: label,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        child: Container(
          constraints: const BoxConstraints(minHeight: AppSizes.minTouch - 8),
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.xs,
          ),
          decoration: BoxDecoration(
            color: AppColors.panel,
            borderRadius: BorderRadius.circular(AppRadius.pill),
            border: Border.all(color: AppColors.hairline),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                !online
                    ? Icons.cloud_off_outlined
                    : pending > 0
                    ? Icons.cloud_upload_outlined
                    : Icons.cloud_done_outlined,
                size: 18,
                color: color,
              ),
              if (!short || pending > 0) const SizedBox(width: AppSpacing.sm),
              Flexible(
                child: Text(
                  !short
                      ? label
                      : pending > 0
                      ? '$pending'
                      : '',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelMedium
                      ?.copyWith(color: AppColors.text),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
