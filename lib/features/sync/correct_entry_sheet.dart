import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/db/app_database.dart';
import '../../data/models/models.dart';
import '../../design/design.dart';
import '../../providers/providers.dart';
import '../common/common_widgets.dart';
import '../nesting/nesting_screen.dart';

/// Corrects an entry the server refused, and sends it again: the part and the
/// pieces of a receipt, the frames of a run. Everything else it was saved with
/// (time, frame number, photo) stays as it was.
class CorrectEntrySheet extends ConsumerStatefulWidget {
  const CorrectEntrySheet({super.key, required this.row});

  final OutboxRow row;

  static bool canCorrect(OutboxRow row) =>
      row.kind == OutboxKind.nesting || row.kind == OutboxKind.patternRun;

  static Future<void> show(BuildContext context, OutboxRow row) => showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: context.v.bg2,
        showDragHandle: true,
        constraints: const BoxConstraints(maxWidth: 620),
        builder: (_) => CorrectEntrySheet(row: row),
      );

  @override
  ConsumerState<CorrectEntrySheet> createState() => _CorrectEntrySheetState();
}

class _CorrectEntrySheetState extends ConsumerState<CorrectEntrySheet> {
  late final Map<String, dynamic> _payload =
      Map<String, dynamic>.from(jsonDecode(widget.row.payload) as Map);
  late final _number = TextEditingController(text: '${_payload[_numberKey]}');

  /// Chosen here; null while it is the part the entry was saved with.
  Part? _part;
  bool _saving = false;
  String? _error;

  bool get _isReceipt => widget.row.kind == OutboxKind.nesting;
  String get _numberKey => _isReceipt ? 'quantity' : 'frame_count';

  @override
  void dispose() {
    _number.dispose();
    super.dispose();
  }

  Future<void> _pickPart() async {
    final chosen = await showModalBottomSheet<Part>(
      context: context,
      isScrollControlled: true,
      backgroundColor: context.v.bg2,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 620),
      builder: (_) => const PartPickerSheet(),
    );
    if (chosen != null && mounted) setState(() => _part = chosen);
  }

  /// The summary with the new part and number: 'ID10-01 #3 · 47659644 ×60' or
  /// 'RB-01 × 4 frames'.
  String _summary(int number) {
    final old = widget.row.summary;
    if (!_isReceipt) return old.replaceFirst(RegExp(r'× \d+ frames$'), '× $number frames');
    final part = _part;
    if (part == null) return old.replaceFirst(RegExp(r'×\d+$'), '×$number');
    final cut = old.lastIndexOf(' · ');
    return '${cut < 0 ? '' : old.substring(0, cut + 3)}${part.unpaintedPn} ×$number';
  }

  Future<void> _save() async {
    final number = int.tryParse(_number.text.trim()) ?? 0;
    if (number <= 0) {
      setState(() => _error = _isReceipt
          ? 'Enter how many pieces were received.'
          : 'Enter how many frames were run.');
      return;
    }
    setState(() => _saving = true);

    final part = _part;
    final sent = await ref.read(syncServiceProvider).correct(
          widget.row.id,
          summary: _summary(number),
          payload: {
            ..._payload,
            _numberKey: number,
            if (part != null) 'part_id': part.id,
            if (part?.colorShade != null) 'shade': part!.colorShade,
          },
        );
    if (!mounted) return;
    Navigator.pop(context);
    sent
        ? VToast.success(context, 'Corrected', detail: 'Recorded on this device. It uploads on its own.')
        : VToast.info(context, 'This entry is no longer waiting. Nothing was changed.');
  }

  @override
  Widget build(BuildContext context) {
    final v = context.v;
    final part = _part;

    return Padding(
      padding: EdgeInsets.only(
        left: VSpace.xl,
        right: VSpace.xl,
        bottom: MediaQuery.viewInsetsOf(context).bottom + VSpace.xl,
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            VSectionTitle(title: 'Correct this entry', subtitle: widget.row.summary),
            if (widget.row.lastError != null) ...[
              Text(
                widget.row.lastError!,
                style: context.text.bodySmall?.copyWith(color: v.bad, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: VSpace.md),
            ],
            if (_isReceipt) ...[
              if (part != null) ...[
                PartIdentity(part: part),
                const SizedBox(height: VSpace.sm),
              ],
              VButton.ghost(
                label: 'Choose a different part',
                icon: Icons.search_rounded,
                size: VButtonSize.small,
                onPressed: _pickPart,
              ),
              const SizedBox(height: VSpace.md),
            ],
            VInput(
              controller: _number,
              label: _isReceipt ? 'Pieces received' : 'Frames',
              large: true,
              keyboardType: const TextInputType.numberWithOptions(decimal: false),
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              errorText: _error,
              onSubmitted: (_) => _save(),
            ),
            const SizedBox(height: VSpace.lg),
            VButton(
              label: 'Save and send again',
              icon: Icons.check_rounded,
              size: VButtonSize.large,
              expand: true,
              loading: _saving,
              onPressed: _saving ? null : _save,
            ),
          ],
        ),
      ),
    );
  }
}
