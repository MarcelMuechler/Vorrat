import 'dart:math';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:provider/provider.dart';

import '../api/client.dart';
import '../l10n/app_localizations.dart';
import '../models/models.dart';
import '../state/scan_history.dart';
import '../state/scan_queue.dart';
import '../state/stock_provider.dart';
import '../util/format.dart';
import '../util/secure_context.dart';
import '../widgets/add_batch_sheet.dart';
import '../widgets/off_search_dialog.dart';
import 'pending_scans_screen.dart';
import 'product_detail_screen.dart';
import 'scan_history_screen.dart';

/// What a scan does, chosen up front instead of after the fact (#69) --
/// scanning repeatedly in Open/Consume/Discard mode acts on each barcode
/// immediately, similar to how Barcode Buddy's mode-first workflow works.
/// Add is the default and behaves exactly like before #69.
enum ScanMode { add, open, consume, discard }

class ScanScreen extends StatefulWidget {
  const ScanScreen({super.key});

  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

/// A permissive sanity check, not a full barcode-format validator -- only
/// rejects the obviously-malformed (empty, or a numeric format with clearly
/// the wrong digit count for what it claims to be). Anything that merely
/// isn't in the local DB or on Open Food Facts is still a valid lookup, not
/// a validation failure.
bool isPlausibleBarcode(String value, [BarcodeFormat? format]) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return false;
  switch (format) {
    case BarcodeFormat.ean13:
      return RegExp(r'^\d{13}$').hasMatch(trimmed);
    case BarcodeFormat.ean8:
      return RegExp(r'^\d{8}$').hasMatch(trimmed);
    case BarcodeFormat.upcA:
      return RegExp(r'^\d{12}$').hasMatch(trimmed);
    case BarcodeFormat.upcE:
      return RegExp(r'^\d{6,8}$').hasMatch(trimmed);
    default:
      // QR/DataMatrix/PDF417 encode arbitrary data, and Code128/Code39/etc.
      // vary too much in length to check meaningfully -- just require
      // something was actually detected. Also used for manual entry, where
      // the format isn't known: a loose digit-length check covers the
      // common EAN/UPC range without rejecting valid non-numeric formats.
      return format == null ? RegExp(r'^\d{6,14}$').hasMatch(trimmed) : true;
  }
}

/// How much one scan takes in Consume/Discard mode: the product's opt-in
/// default (#332), capped at what's actually in the batch, or the whole
/// batch when no default is set. Prompting instead would defeat the
/// no-prompt mode (#69); a measured product just needs the amount recorded
/// once, on the product.
double _scanAmount(Product product, StockItem batch) =>
    min(product.defaultConsumeAmount ?? batch.amount, batch.amount);

/// "0.25 l" -- in the snackbar so a wrong default is visible immediately
/// rather than discovered a week later.
String _amountLabel(Product product, double amount) => '${formatAmount(amount)} ${product.quantityUnit}';

class _ScanScreenState extends State<ScanScreen> {
  bool _handling = false;
  String? _lastRejected;
  ScanMode _mode = ScanMode.add;

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (_handling) return;
    final barcode = capture.barcodes.firstOrNull;
    final code = barcode?.rawValue;
    if (code == null) return;

    if (!isPlausibleBarcode(code, barcode!.format)) {
      // onDetect fires on every camera frame while the same (bad) value is
      // in view -- only tell the user once per distinct value instead of
      // spamming a snackbar per frame.
      if (_lastRejected != code) {
        _lastRejected = code;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(AppLocalizations.of(context)!.invalidBarcodeMessage)),
        );
      }
      return;
    }
    _lastRejected = null;
    await _lookUp(code);
  }

  Future<void> _enterManually() async {
    final l10n = AppLocalizations.of(context)!;
    final controller = TextEditingController();
    final code = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.enterBarcodeTitle),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.number,
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(l10n.cancelButton)),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: Text(l10n.lookUpButton),
          ),
        ],
      ),
    );
    if (code == null || code.isEmpty || !mounted) return;
    if (!isPlausibleBarcode(code)) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.invalidBarcodeMessage)));
      return;
    }
    await _lookUp(code);
  }

  Future<void> _openHistory() async {
    final code = await Navigator.of(
      context,
    ).push<String>(MaterialPageRoute(builder: (_) => const ScanHistoryScreen()));
    if (code != null) await _lookUp(code);
  }

  Future<void> _lookUp(String code) async {
    if (_handling) return;
    setState(() => _handling = true);
    final api = context.read<ApiClient>();
    final queue = context.read<ScanQueue>();
    final history = context.read<ScanHistory>();
    try {
      final result = await api.lookupBarcode(code);
      if (!mounted) return;
      final name = result.localProduct?.name ?? result.prefill?.name;
      if (name != null) await history.add(code, name);
      if (!mounted) return;
      if (_mode == ScanMode.add) {
        final existing = result.localProduct;
        if (existing != null) {
          // Known product: stay on this screen and add a batch inline via a
          // bottom sheet (#98) instead of a full-screen round trip -- the
          // other three modes already act in place, and Add was the odd one
          // out for someone unloading a full grocery haul. Unknown barcodes
          // still need the full ProductDetailScreen form below, since there's
          // a whole product to create first.
          final added = await AddBatchSheet.show(context, existing, initialAmount: result.barcodeAmount);
          if (!mounted) return;
          if (added == true) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(AppLocalizations.of(context)!.addedToStockMessage(existing.name))),
            );
          }
        } else {
          var prefill = result.prefill;
          if (prefill == null) {
            // Genuine miss: the product may be on OFF under another code, so
            // offer a name search before the blank form (#337).
            final choice = await OffSearchDialog.show(context, code);
            if (!mounted || choice == null) return;
            prefill = choice.prefill;
          }
          await Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => ProductDetailScreen(barcode: code, prefill: prefill)),
          );
        }
      } else {
        await _actOnScan(api, result);
      }
    } on http.ClientException catch (_) {
      // A connection-level failure (package:http wraps SocketException into
      // this on IO platforms too, see ClientException docs) -- worth queuing
      // for later rather than just failing, unlike a real API error below.
      await queue.add(code);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppLocalizations.of(context)!.savedForLater(queue.length))),
      );
    } on ApiException catch (e) {
      if (e.statusCode == 503) {
        // The backend reached us fine, but couldn't reach/answer from Open
        // Food Facts (network outage on the server side, see #260) -- a
        // transient failure just like the connection-level one above, and
        // just as retryable, so it gets the same queue-and-retry treatment
        // rather than the raw-exception message below or being treated as
        // a genuine "not found".
        await queue.add(code);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(AppLocalizations.of(context)!.offLookupUnavailableSavedForLater(queue.length)),
          ),
        );
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(AppLocalizations.of(context)!.lookupFailed('$e'))),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(AppLocalizations.of(context)!.lookupFailed('$e'))),
        );
      }
    } finally {
      if (mounted) setState(() => _handling = false);
    }
  }

  /// Open/Consume/Discard mode: acts immediately on the soonest-best-before
  /// batch of a known product (already the API's default order -- see
  /// ProductBatchesScreen), whole-batch, no prompt (#69's decision). Stays
  /// on this screen either way, ready for the next scan. If there's nothing
  /// to act on -- an unknown barcode, or a known product with no stock --
  /// shows an error and stays in the same mode rather than falling back to
  /// Add (#69's decision).
  Future<void> _actOnScan(ApiClient api, BarcodeLookupResult result) async {
    final l10n = AppLocalizations.of(context)!;
    final product = result.localProduct;
    final batches = product != null ? await api.listStock(productId: product.id) : <StockItem>[];
    if (!mounted) return;
    if (product == null || batches.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.nothingToActOn)));
      return;
    }
    final batch = batches.first;
    final stock = context.read<StockProvider>();
    switch (_mode) {
      case ScanMode.add:
        return; // unreachable -- Add is handled entirely by _lookUp
      case ScanMode.open:
        // Skip batches already opened -- unlike the manual UI's per-batch
        // "Open" button (only shown while canOpen), acting on batches.first
        // unconditionally would silently reset an already-set openedAt.
        final unopened = batches.where((b) => b.openedAt == null);
        if (unopened.isEmpty) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(l10n.nothingToActOn)));
          return;
        }
        await stock.markOpened(unopened.first.id);
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(l10n.scannedOpened(product.name))));
      case ScanMode.consume:
        // Use up what's already open before breaking into a sealed one
        // (#331). An opened jar goes off long before an unopened one with a
        // later date, and _effective_expiry only knows that when the product
        // has default_open_shelf_life_days set -- which most won't. Discard
        // below deliberately keeps batches.first: what you throw away really
        // is the soonest-expiring one, opened or not.
        final opened = batches.where((b) => b.openedAt != null);
        final toConsume = opened.isNotEmpty ? opened.first : batch;
        final usedAmount = _scanAmount(product, toConsume);
        await stock.consume(toConsume.id, usedAmount, reason: 'used');
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.scannedUsedAmount(product.name, _amountLabel(product, usedAmount)))),
        );
      case ScanMode.discard:
        final discardedAmount = _scanAmount(product, batch);
        await stock.consume(batch.id, discardedAmount, reason: 'spoiled');
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.scannedDiscardedAmount(product.name, _amountLabel(product, discardedAmount))),
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final pendingCount = context.watch<ScanQueue>().length;
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.scanTitle),
        actions: [
          IconButton(
            icon: const Icon(Icons.keyboard),
            tooltip: l10n.enterManuallyTooltip,
            onPressed: _handling ? null : _enterManually,
          ),
          IconButton(
            icon: const Icon(Icons.history),
            tooltip: l10n.recentlyScanned,
            onPressed: _handling ? null : _openHistory,
          ),
          if (pendingCount > 0)
            IconButton(
              icon: Badge(label: Text('$pendingCount'), child: const Icon(Icons.pending_actions)),
              tooltip: l10n.pendingScans,
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const PendingScansScreen()),
              ),
            ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            // Four segments with locale-dependent label lengths (e.g. German
            // "Verbrauchen") don't fit a labeled SegmentedButton on a narrow
            // phone screen -- a scrollable row just clips the last segment
            // off the edge with no visible affordance (#199). Icon-only
            // (with a tooltip) below the breakpoint keeps every mode
            // reachable by a plain tap regardless of screen width or locale.
            child: LayoutBuilder(
              builder: (context, constraints) {
                final showLabels = constraints.maxWidth >= 560;
                Widget? label(String text) => showLabels ? Text(text) : null;
                return SegmentedButton<ScanMode>(
                  segments: [
                    ButtonSegment(
                      value: ScanMode.add,
                      icon: const Icon(Icons.add_circle_outline),
                      label: label(l10n.scanModeAdd),
                      tooltip: showLabels ? null : l10n.scanModeAdd,
                    ),
                    ButtonSegment(
                      value: ScanMode.open,
                      icon: const Icon(Icons.lock_open),
                      label: label(l10n.scanModeOpen),
                      tooltip: showLabels ? null : l10n.scanModeOpen,
                    ),
                    ButtonSegment(
                      value: ScanMode.consume,
                      icon: const Icon(Icons.check_circle_outline),
                      label: label(l10n.scanModeUse),
                      tooltip: showLabels ? null : l10n.scanModeUse,
                    ),
                    ButtonSegment(
                      value: ScanMode.discard,
                      icon: const Icon(Icons.delete_outline),
                      label: label(l10n.scanModeDiscard),
                      tooltip: showLabels ? null : l10n.scanModeDiscard,
                    ),
                  ],
                  selected: {_mode},
                  onSelectionChanged: (selected) => setState(() => _mode = selected.first),
                );
              },
            ),
          ),
          Expanded(
            child: Stack(
              children: [
                MobileScanner(
                  onDetect: _onDetect,
                  errorBuilder: (context, error) =>
                      Center(child: Text(_cameraErrorMessage(l10n, error))),
                ),
                if (_handling) const Center(child: CircularProgressIndicator()),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

extension _FirstOrNull<T> on List<T> {
  T? get firstOrNull => isEmpty ? null : first;
}

/// Maps a [MobileScannerException] to a localized message for the camera
/// preview's errorBuilder -- `error.errorCode.message` is the `mobile_scanner`
/// package's own hardcoded English text and never goes through
/// [AppLocalizations] (#251). Only the error codes realistically reachable
/// from a failed camera start (no camera/no `MediaDevices` support, denied
/// permission, some other platform failure) get a specific message; every
/// other code (controller lifecycle misuse, not user-facing in practice)
/// falls back to a generic localized "scanning unavailable" message.
String _cameraErrorMessage(AppLocalizations l10n, MobileScannerException error) {
  switch (error.errorCode) {
    case MobileScannerErrorCode.unsupported:
      // On web the same error code covers "this browser/device has no camera
      // API" and "the page isn't a secure context, so the camera API was
      // withheld" -- only the second is fixable by the user (#329).
      return cameraBlockedByInsecureOrigin ? l10n.cameraInsecureOrigin : l10n.cameraUnsupported;
    case MobileScannerErrorCode.permissionDenied:
      return l10n.cameraPermissionDenied;
    case MobileScannerErrorCode.genericError:
      return l10n.cameraGenericError;
    default:
      return l10n.cameraUnavailable;
  }
}
