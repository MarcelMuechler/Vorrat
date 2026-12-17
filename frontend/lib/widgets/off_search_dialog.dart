import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../api/client.dart';
import '../l10n/app_localizations.dart';
import '../models/models.dart';

/// Shown when a scanned barcode is unknown locally and on Open Food Facts
/// (#337): the product is often listed there under a different code, so offer
/// a name search before dropping into a blank form.
///
/// Pops `(prefill: p)` when a result is picked (already carrying [barcode]),
/// `(prefill: null)` for "enter manually", and null when dismissed.
class OffSearchDialog extends StatefulWidget {
  final String barcode;
  const OffSearchDialog({super.key, required this.barcode});

  static Future<({ProductPrefill? prefill})?> show(BuildContext context, String barcode) =>
      showDialog<({ProductPrefill? prefill})>(
        context: context,
        builder: (_) => OffSearchDialog(barcode: barcode),
      );

  @override
  State<OffSearchDialog> createState() => _OffSearchDialogState();
}

class _OffSearchDialogState extends State<OffSearchDialog> {
  final _controller = TextEditingController();
  List<ProductPrefill>? _results;
  bool _busy = false;
  bool _failed = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final q = _controller.text.trim();
    if (q.length < 2) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final results = await context.read<ApiClient>().searchOff(q, widget.barcode);
      if (mounted) setState(() => _results = results);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AlertDialog(
      title: Text(l10n.offSearchTitle),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _controller,
              autofocus: true,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                labelText: l10n.offSearchHint,
                suffixIcon: IconButton(icon: const Icon(Icons.search), onPressed: _busy ? null : _search),
              ),
              onSubmitted: (_) => _search(),
            ),
            if (_busy) const Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator()),
            if (_failed) Padding(padding: const EdgeInsets.all(12), child: Text(l10n.offSearchFailed)),
            if (_results != null && _results!.isEmpty)
              Padding(padding: const EdgeInsets.all(12), child: Text(l10n.offSearchNoResults)),
            if (_results != null && _results!.isNotEmpty)
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final r in _results!)
                      ListTile(
                        title: Text(r.name),
                        subtitle: r.category == null ? null : Text(r.category!),
                        onTap: () => Navigator.pop(context, (prefill: r)),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, (prefill: null)), child: Text(l10n.offSearchManual)),
      ],
    );
  }
}
