import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../api/client.dart';
import '../l10n/app_localizations.dart';
import '../models/models.dart';
import '../state/stock_provider.dart';
import '../util/format.dart';

/// Stock-take (#336): walk one location, set what's actually there. Only
/// changed rows are sent; the backend books shortfalls as `correction`
/// consumption, so fixing drift never shows up as waste.
class StockTakeScreen extends StatefulWidget {
  const StockTakeScreen({super.key});

  @override
  State<StockTakeScreen> createState() => _StockTakeScreenState();
}

class _StockTakeScreenState extends State<StockTakeScreen> {
  List<Location> _locations = [];
  List<StockItem> _items = [];
  int? _locationId;
  bool _loading = true;
  bool _saving = false;
  // Edited amounts keyed by "locationId:productId", so edits survive
  // switching location and back.
  final Map<String, double> _edits = {};
  final Map<String, TextEditingController> _controllers = {};

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    final api = context.read<ApiClient>();
    final results = await Future.wait([api.listLocations(), api.listStock()]);
    if (!mounted) return;
    setState(() {
      _locations = results[0] as List<Location>;
      _items = results[1] as List<StockItem>;
      _locationId = _locations.isEmpty ? null : _locations.first.id;
      _loading = false;
    });
  }

  /// Tracked amount per product (id -> amount) within one location.
  Map<int, double> _sumBy(Iterable<StockItem> items) {
    final sums = <int, double>{};
    for (final i in items) {
      sums[i.productId] = (sums[i.productId] ?? 0) + i.amount;
    }
    return sums;
  }

  Future<void> _save() async {
    final l10n = AppLocalizations.of(context)!;
    // Backend sets per-product totals, the screen counts one location: target
    // = everything tracked for the product + this-location changes.
    final totals = _sumBy(_items);
    final targets = <int, double>{};
    for (final loc in _locations) {
      final here = _sumBy(_items.where((i) => i.locationId == loc.id));
      for (final e in here.entries) {
        final edited = _edits['${loc.id}:${e.key}'];
        if (edited == null || (edited - e.value).abs() < 1e-9) continue;
        targets[e.key] = (targets[e.key] ?? totals[e.key]!) + edited - e.value;
      }
    }
    if (targets.isEmpty) {
      Navigator.of(context).pop();
      return;
    }
    setState(() => _saving = true);
    final api = context.read<ApiClient>();
    final stock = context.read<StockProvider>();
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    try {
      await api.stockTake([
        for (final e in targets.entries) {'product_id': e.key, 'amount': e.value < 0 ? 0 : e.value},
      ]);
      await stock.refresh();
      messenger.showSnackBar(SnackBar(content: Text(l10n.stockTakeSaved(targets.length))));
      navigator.pop();
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        messenger.showSnackBar(SnackBar(content: Text(l10n.couldNotSave(apiFailureReason(e, l10n)))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final rows = _sumBy(_items.where((i) => i.locationId == _locationId));
    final names = {for (final i in _items) i.productId: i.productName};
    final ids = rows.keys.toList()..sort((a, b) => names[a]!.compareTo(names[b]!));
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.stockTakeTitle),
        actions: [TextButton(onPressed: _saving || _loading ? null : _save, child: Text(l10n.saveButton))],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: DropdownButtonFormField<int>(
                    initialValue: _locationId,
                    decoration: InputDecoration(labelText: l10n.locationLabel),
                    items: [for (final l in _locations) DropdownMenuItem(value: l.id, child: Text(l.name))],
                    onChanged: (v) => setState(() => _locationId = v),
                  ),
                ),
                Expanded(
                  child: ListView(
                    children: [
                      for (final id in ids)
                        ListTile(
                          title: Text(names[id]!),
                          trailing: SizedBox(
                            width: 96,
                            child: TextField(
                              key: ValueKey('$_locationId:$id'),
                              controller: _controllers.putIfAbsent(
                                '$_locationId:$id',
                                () => TextEditingController(text: formatAmount(_edits['$_locationId:$id'] ?? rows[id]!)),
                              ),
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                              textAlign: TextAlign.end,
                              onChanged: (v) {
                                final n = double.tryParse(v.replaceAll(',', '.'));
                                if (n != null && n >= 0) {
                                  _edits['$_locationId:$id'] = n;
                                } else {
                                  _edits.remove('$_locationId:$id');
                                }
                              },
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}
