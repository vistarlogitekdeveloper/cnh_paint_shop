import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/db/app_database.dart';
import '../../design/design.dart';
import '../../providers/providers.dart';
import '../../router/app_router.dart';
import '../common/common_widgets.dart';

/// What was entered on this device for [lineId] on [day] and has not gone up
/// yet, at the top of the register it belongs to. Without it an entry made in a
/// dead spot would be nowhere to be seen, and be entered again.
class WaitingEntries extends ConsumerWidget {
  const WaitingEntries({
    super.key,
    required this.kind,
    required this.lineId,
    required this.day,
    required this.onUploaded,
  });

  final OutboxKind kind;
  final String lineId;
  final DateTime day;

  /// Entries have left the queue: the register has them now.
  final VoidCallback onUploaded;

  List<OutboxRow> _mine(List<OutboxRow> rows) => [
        for (final row in rows)
          if (row.kind == kind &&
              DateUtils.isSameDay(row.queuedAt, day) &&
              (jsonDecode(row.payload) as Map)['line_id'] == lineId)
            row,
      ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.listen(syncQueueProvider, (before, after) {
      final had = before?.valueOrNull, has = after.valueOrNull;
      if (had != null && has != null && _mine(has).length < _mine(had).length) onUploaded();
    });
    final rows = _mine(ref.watch(syncQueueProvider).valueOrNull ?? const []);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final row in rows.reversed)
          Padding(
            padding: const EdgeInsets.only(bottom: VSpace.sm),
            child: _WaitingRow(row: row),
          ),
      ],
    );
  }
}

class _WaitingRow extends StatelessWidget {
  const _WaitingRow({required this.row});

  final OutboxRow row;

  @override
  Widget build(BuildContext context) {
    final v = context.v;
    final refused = row.state == OutboxState.conflict;
    final status = refused ? VStatus.critical : VStatus.info;

    return VCard(
      onTap: refused ? () => context.go(Routes.syncQueue) : null,
      accentEdge: refused ? v.forStatus(status) : null,
      padding: const EdgeInsets.fromLTRB(VSpace.lg, VSpace.md, VSpace.md, VSpace.md),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(row.summary, style: context.text.titleSmall?.copyWith(fontSize: 13)),
                const SizedBox(height: 2),
                Text(
                  refused
                      ? '${fmtTime(row.queuedAt)} · ${row.lastError} Tap to correct it.'
                      : '${fmtTime(row.queuedAt)} · saved on this device',
                  style: context.text.bodySmall?.copyWith(
                    color: refused ? v.bad : v.txt3,
                    fontSize: 11.5,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: VSpace.sm),
          VPill(
            label: refused ? 'Refused' : 'Waiting to upload',
            status: status,
            compact: true,
          ),
        ],
      ),
    );
  }
}
