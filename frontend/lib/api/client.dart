import 'dart:convert';

import 'package:http/http.dart' as http;

import '../l10n/app_localizations.dart';
import '../models/models.dart';
import '../state/settings_provider.dart';

class BarcodeLookupResult {
  final String source; // local | off | none
  final Product? localProduct;
  final ProductPrefill? prefill;
  /// Pack size of the scanned alternate code, if it has one (#330).
  final double? barcodeAmount;

  BarcodeLookupResult({required this.source, this.localProduct, this.prefill, this.barcodeAmount});
}

/// Thrown for any non-2xx response so callers' try/catch actually sees
/// backend errors instead of silently treating them as success.
class ApiException implements Exception {
  final int statusCode;
  final String body;

  ApiException(this.statusCode, this.body);

  @override
  String toString() => 'Request failed ($statusCode): $body';

  /// A short, user-facing reason for this failure -- for callers to show
  /// instead of [toString]'s raw `$statusCode: $body` (#250).
  ///
  /// FastAPI/Pydantic 422 responses shape [body] as
  /// `{"detail": [{"type": ..., "msg": ..., ...}, ...]}` -- a machine-shaped,
  /// English, validation error that leaks internal schema details if dumped
  /// verbatim into a translated UI (e.g. a German user seeing `String should
  /// have at least 1 character`). This maps the handful of validation `type`
  /// codes this app's own forms can actually trigger -- a required text
  /// field left empty (`string_too_short`, e.g. an empty product/location
  /// name), or a number that must be positive and finite (`greater_than`/
  /// `greater_than_equal`/`finite_number`, e.g. amount/price/thresholds) --
  /// to an already-translated string reused from elsewhere in the app,
  /// rather than adding a new one per case.
  ///
  /// A plain `{"detail": "..."}` string (this backend's own hand-written
  /// conflict/business-rule messages, e.g. "A product with this barcode
  /// already exists") is shown as-is: it's already short and human-readable,
  /// not a schema dump, so there's nothing to translate it into.
  ///
  /// Anything else -- a non-JSON body, or a validation `type` this app's
  /// forms don't expect to hit -- falls back to one generic localized
  /// message instead of the raw body.
  String reason(AppLocalizations l10n) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final detail = decoded['detail'];
        if (detail is List && detail.isNotEmpty && detail.first is Map) {
          switch ((detail.first as Map)['type']) {
            case 'string_too_short':
              return l10n.nameRequired;
            case 'greater_than':
            case 'greater_than_equal':
            case 'finite_number':
              return l10n.amountInvalid;
          }
        } else if (detail is String && detail.isNotEmpty) {
          return detail;
        }
      }
    } catch (_) {
      // Not JSON, or not the shape we expect -- fall through to generic.
    }
    return l10n.invalidInputGeneric;
  }
}

/// `error is ApiException ? error.reason(l10n) : '$error'` -- the one
/// non-[ApiException] case call sites still fall back to (a
/// [TimeoutException] etc., which has no friendlier form to offer).
String apiFailureReason(Object error, AppLocalizations l10n) {
  return error is ApiException ? error.reason(l10n) : '$error';
}

/// Throws [ApiException] unless [res] is 2xx, and otherwise hands it back --
/// so every verb helper below can wrap its own response and no call site can
/// forget the check.
http.Response _checked(http.Response res) {
  if (res.statusCode < 200 || res.statusCode >= 300) {
    throw ApiException(res.statusCode, res.body);
  }
  return res;
}

/// Extension-based guess, matching the backend's own whitelist
/// (products.py's _ALLOWED_IMAGE_TYPES) -- image_picker's XFile.mimeType
/// isn't reliably populated across platforms, so this is the simplest thing
/// that actually works rather than a real (and equally guessable) magic-byte
/// sniff. Defaults to JPEG: both platform image pickers hand back a .jpg for
/// camera captures, so an unrecognized/missing extension is far more likely
/// a bare filename than a real non-image upload -- and the backend has the
/// final say regardless.
http.MediaType _imageContentType(String filename) {
  final ext = filename.toLowerCase().split('.').last;
  return switch (ext) {
    'png' => http.MediaType('image', 'png'),
    'webp' => http.MediaType('image', 'webp'),
    'gif' => http.MediaType('image', 'gif'),
    _ => http.MediaType('image', 'jpeg'),
  };
}

class ApiClient {
  final SettingsProvider settings;

  ApiClient(this.settings);

  /// Applied to every request issued through [_get]/[_post]/[_patch]/[_delete]
  /// so a slow or wedged connection surfaces as a catchable [TimeoutException]
  /// instead of leaving a spinner or disabled save action pending forever
  /// (#233). [checkHealth] keeps its own shorter, self-contained timeout.
  static const Duration _timeout = Duration(seconds: 15);

  /// Uploads are user-initiated transfers, not interactive requests: a backup
  /// restore may be up to 500 MB (the backend's `_MAX_RESTORE_BYTES`) over
  /// household WiFi to a Raspberry Pi, and the server-side validation and file
  /// swap follow the upload. Under [_timeout] the client gave up while the
  /// server went on to finish, reporting a *successful* restore as failed and
  /// inviting a retry on top of an in-flight one (#335).
  static const Duration _uploadTimeout = Duration(minutes: 10);

  // Empty serverUrl means "relative to current origin" — correct for the
  // web build served by the backend itself (direct or via HA Ingress, which
  // forwards API paths the same way it forwards the HTML/JS). Native builds
  // and local web dev (served from a different origin than uvicorn) need an
  // explicit LAN/localhost URL configured once in Settings.
  String get _baseUrl => settings.serverUrl;

  Uri _uri(String path, [Map<String, String>? query]) {
    // path is written as '/api/...' at call sites for readability, but the
    // leading slash must be dropped when there's no explicit baseUrl: a
    // root-relative reference ("/api/...") resolves against the origin root
    // and ignores <base href>'s path, which breaks HA Ingress (served under
    // a dynamic per-session path prefix). A base-relative reference
    // ("api/...", no leading slash) resolves against <base href> correctly
    // in every mode: standalone, Ingress, and native/local-dev (explicit
    // baseUrl, joined with a slash below).
    final relativePath = path.startsWith('/') ? path.substring(1) : path;
    final full = _baseUrl.isEmpty ? relativePath : '$_baseUrl/$relativePath';
    return Uri.parse(full).replace(queryParameters: query);
  }

  // Shared request helpers (#233): every call site funnels through one of
  // these four instead of calling package:http directly, so the bounded
  // [_timeout] lives in exactly one place per verb rather than being
  // sprinkled across every call site.
  Future<http.Response> _get(String path, [Map<String, String>? query]) async {
    return _checked(await http.get(_uri(path, query)).timeout(_timeout));
  }

  Future<http.Response> _post(String path, [Object? body]) async {
    return _checked(
      await http
          .post(
            _uri(path),
            headers: body == null ? null : {'content-type': 'application/json'},
            body: body == null ? null : jsonEncode(body),
          )
          .timeout(_timeout),
    );
  }

  Future<http.Response> _patch(String path, Object body) async {
    return _checked(
      await http
          .patch(_uri(path), headers: {'content-type': 'application/json'}, body: jsonEncode(body))
          .timeout(_timeout),
    );
  }

  Future<http.Response> _delete(String path) async {
    return _checked(await http.delete(_uri(path)).timeout(_timeout));
  }

  /// Returns the decoded /api/health body (includes "version"), or null if
  /// the server couldn't be reached — lets callers show which version is
  /// actually running instead of just a yes/no reachability check.
  Future<Map<String, dynamic>?> checkHealth() async {
    try {
      final res = await http.get(_uri('/api/health')).timeout(const Duration(seconds: 5));
      if (res.statusCode != 200) return null;
      return jsonDecode(res.body) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<List<Location>> listLocations() async {
    final res = await _get('/api/locations');
    final list = jsonDecode(res.body) as List;
    return list.map((e) => Location.fromJson(e)).toList();
  }

  Future<Location> createLocation(String name) async {
    final res = await _post('/api/locations', {'name': name});
    return Location.fromJson(jsonDecode(res.body));
  }

  Future<Location> renameLocation(int id, String name) async {
    final res = await _patch('/api/locations/$id', {'name': name});
    return Location.fromJson(jsonDecode(res.body));
  }

  Future<void> deleteLocation(int id) async {
    await _delete('/api/locations/$id');
  }

  Future<List<Category>> listCategories({int? limit, int? offset}) async {
    final query = <String, String>{};
    if (limit != null) query['limit'] = '$limit';
    if (offset != null) query['offset'] = '$offset';
    final res = await _get('/api/categories', query);
    final list = jsonDecode(res.body) as List;
    return list.map((e) => Category.fromJson(e)).toList();
  }

  Future<Category> createCategory(String name) async {
    final res = await _post('/api/categories', {'name': name});
    return Category.fromJson(jsonDecode(res.body));
  }

  Future<Category> renameCategory(int id, String name) async {
    final res = await _patch('/api/categories/$id', {'name': name});
    return Category.fromJson(jsonDecode(res.body));
  }

  Future<void> deleteCategory(int id) async {
    await _delete('/api/categories/$id');
  }

  Future<Product> createProduct(Map<String, dynamic> payload) async {
    final res = await _post('/api/products', payload);
    return Product.fromJson(jsonDecode(res.body));
  }

  Future<List<Product>> listProducts({String? search, int? limit, int? offset}) async {
    final query = <String, String>{};
    if (search != null && search.isNotEmpty) query['search'] = search;
    if (limit != null) query['limit'] = '$limit';
    if (offset != null) query['offset'] = '$offset';
    final res = await _get('/api/products', query);
    final list = jsonDecode(res.body) as List;
    return list.map((e) => Product.fromJson(e)).toList();
  }

  Future<Product> getProduct(int id) async {
    final res = await _get('/api/products/$id');
    return Product.fromJson(jsonDecode(res.body));
  }

  Future<Product> updateProduct(int id, Map<String, dynamic> payload) async {
    final res = await _patch('/api/products/$id', payload);
    return Product.fromJson(jsonDecode(res.body));
  }

  /// Folds [id] into [intoProductId] and deletes it, moving its stock,
  /// history, shopping-list references and barcodes across (#333). Returns
  /// the kept product.
  Future<Product> mergeProduct(int id, int intoProductId) async {
    final res = await _post('/api/products/$id/merge', {'into_product_id': intoProductId});
    return Product.fromJson(jsonDecode(res.body));
  }

  Future<void> deleteProduct(int id) async {
    await _delete('/api/products/$id');
  }

  /// Adds an alternate/extra scannable code for this product (#208) -- e.g.
  /// a different pack size or a regional/reprinted barcode -- so a later
  /// [lookupBarcode] on that code resolves to this same product instead of
  /// offering to create a duplicate. Throws [ApiException] (409) if the code
  /// is already used as this or another product's barcode.
  Future<Product> addProductBarcode(int id, String code, {double? amount}) async {
    final res = await _post('/api/products/$id/barcodes', {'code': code, 'amount': ?amount});
    return Product.fromJson(jsonDecode(res.body));
  }

  Future<Product> removeProductBarcode(int id, String code) async {
    final res = await _delete('/api/products/$id/barcodes/${Uri.encodeComponent(code)}');
    return Product.fromJson(jsonDecode(res.body));
  }

  /// Re-fetches this product's Open Food Facts listing (bypassing the
  /// local-DB-first check [lookupBarcode] does) for the caller to review
  /// and apply via [updateProduct].
  Future<Map<String, dynamic>> refreshProductFromOff(int id) async {
    final res = await _post('/api/products/$id/refresh-from-off');
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  /// Uploads a custom product photo (#210), for products with no Open Food
  /// Facts image_url to fall back to. The only multipart call site in this
  /// client -- every other POST/PATCH sends JSON -- so it doesn't go through
  /// [_post]. Takes raw [bytes] rather than an image_picker XFile so this
  /// file stays free of a picker-package dependency; [filename] is only used
  /// to guess a content type via [_imageContentType] (the backend never
  /// trusts the name itself for the saved path). Throws [ApiException] (415)
  /// if the backend rejects the guessed content type as non-image.
  Future<Product> uploadProductImage(int id, {required List<int> bytes, required String filename}) async {
    final request = http.MultipartRequest('POST', _uri('/api/products/$id/image'))
      ..files.add(
        http.MultipartFile.fromBytes(
          'file',
          bytes,
          filename: filename,
          contentType: _imageContentType(filename),
        ),
      );
    final streamed = await request.send().timeout(_uploadTimeout);
    final res = _checked(await http.Response.fromStream(streamed));
    return Product.fromJson(jsonDecode(res.body));
  }

  /// Resolves a possibly-relative `image_url` (a locally uploaded photo,
  /// e.g. "/uploads/3-ab12cd34.jpg") the same way [exportStockCsvUrl] et al.
  /// resolve API paths -- against an explicit server URL when configured, or
  /// against the page's own location otherwise (so it keeps resolving
  /// correctly under HA Ingress's dynamic per-session path prefix). Open
  /// Food Facts URLs are already absolute and pass through unchanged.
  String resolveImageUrl(String imageUrl) {
    final uri = _uri(imageUrl);
    return (uri.hasScheme ? uri : Uri.base.resolveUri(uri)).toString();
  }

  Future<List<StockItem>> listStock({
    int? locationId,
    int? productId,
    String? search,
    int? expiringWithinDays,
    int? categoryId,
    int? limit,
    int? offset,
  }) async {
    final query = <String, String>{};
    if (locationId != null) query['location_id'] = '$locationId';
    if (productId != null) query['product_id'] = '$productId';
    if (search != null && search.isNotEmpty) query['search'] = search;
    if (expiringWithinDays != null) query['expiring_within_days'] = '$expiringWithinDays';
    if (categoryId != null) query['category_id'] = '$categoryId';
    if (limit != null) query['limit'] = '$limit';
    if (offset != null) query['offset'] = '$offset';
    final res = await _get('/api/stock', query);
    final list = jsonDecode(res.body) as List;
    return list.map((e) => StockItem.fromJson(e)).toList();
  }

  /// Stock-take (#336): each `{product_id, amount}` sets that product's total.
  Future<void> stockTake(List<Map<String, dynamic>> items) async {
    await _post('/api/stock/inventory', items);
  }

  Future<void> addStock(Map<String, dynamic> payload) async {
    await _post('/api/stock', payload);
  }

  /// Partial update of one batch. The alternative -- delete and re-add --
  /// writes a `spoiled` consumption-log row, so correcting a typo showed up
  /// as food waste that never happened (#319).
  Future<void> updateStock(int id, Map<String, dynamic> payload) async {
    await _patch('/api/stock/$id', payload);
  }

  Future<void> deleteStock(int id) async {
    await _delete('/api/stock/$id');
  }

  /// Returns the id of the ConsumptionLog row the backend wrote for this
  /// consume -- callers that offer an Undo action need it to later call
  /// [undoConsumeStock] (#160).
  Future<int> consumeStock(int id, double amount, {String reason = 'used'}) async {
    final res = await _post('/api/stock/$id/consume', {'amount': amount, 'reason': reason});
    return (jsonDecode(res.body) as Map<String, dynamic>)['consumption_log_id'] as int;
  }

  /// Atomically reverses [consumeStock]: deletes the ConsumptionLog row
  /// [logId] and recreates the batch it removed in a single backend
  /// transaction (#160) -- unlike a plain [addStock] call, this also removes
  /// the log entry, so an undone consume no longer leaves usage/waste stats
  /// permanently overstated. The undo is server-authoritative (#224): the
  /// backend rebuilds the batch from an immutable snapshot it took at
  /// consume time and ignores any request body, so no stock data is sent.
  /// Throws [ApiException] (404) if the log was already undone, or (409) if
  /// it was not created by a single, undoable consume.
  Future<void> undoConsumeStock(int logId) async {
    await _post('/api/stock/undo/$logId', const {});
  }

  /// Fully consumes (whole remaining amount) every listed entry, logged like
  /// [consumeStock] would for each. Returns the number consumed. Backend is
  /// all-or-nothing: if any id doesn't exist, nothing is changed and this
  /// throws [ApiException] instead.
  Future<int> bulkConsumeStock(List<int> entryIds, {String reason = 'used'}) async {
    final res = await _post('/api/stock/bulk/consume', {
      'entry_ids': entryIds,
      'reason': reason,
    });
    return (jsonDecode(res.body) as Map<String, dynamic>)['consumed'] as int;
  }

  /// Deletes every listed entry (logged as 'spoiled', matching [deleteStock]).
  /// Returns the number deleted. All-or-nothing like [bulkConsumeStock].
  Future<int> bulkDeleteStock(List<int> entryIds) async {
    final res = await _post('/api/stock/bulk/delete', {'entry_ids': entryIds});
    return (jsonDecode(res.body) as Map<String, dynamic>)['deleted'] as int;
  }

  /// Moves every listed entry to [locationId]. Returns the number moved.
  /// All-or-nothing like [bulkConsumeStock]; also throws if [locationId]
  /// doesn't exist.
  Future<int> bulkMoveStock(List<int> entryIds, int locationId) async {
    final res = await _post('/api/stock/bulk/move', {
      'entry_ids': entryIds,
      'location_id': locationId,
    });
    return (jsonDecode(res.body) as Map<String, dynamic>)['moved'] as int;
  }

  /// Batches removed via [consumeStock] or [deleteStock] since [since] (if
  /// given), most-recent-first -- used for the "N wasted this month" summary.
  Future<List<ConsumptionLogEntry>> listConsumptionLog({DateTime? since, DateTime? until, String? reason}) async {
    final query = <String, String>{};
    if (since != null) query['since'] = since.toIso8601String().split('T').first;
    if (until != null) query['until'] = until.toIso8601String().split('T').first;
    if (reason != null) query['reason'] = reason;
    final res = await _get('/api/consumption-log', query);
    final list = jsonDecode(res.body) as List;
    return list.map((e) => ConsumptionLogEntry.fromJson(e)).toList();
  }

  Future<void> markStockOpened(int id) async {
    final today = DateTime.now().toIso8601String().split('T').first;
    await _patch('/api/stock/$id', {'opened_at': today});
  }

  /// The stock CSV export is downloaded by opening this URL directly
  /// (server sets Content-Disposition) rather than fetched and saved here --
  /// no cross-platform file-save API is otherwise in this app's dependencies.
  /// Unlike the relative URIs [_uri] returns for plain http calls (which
  /// `package:http` resolves against the page location on web), url_launcher
  /// requires an absolute URI with a scheme, so resolve against Uri.base
  /// when there's no explicit server URL configured.
  Uri exportStockCsvUrl() {
    final uri = _uri('/api/stock/export.csv');
    return uri.hasScheme ? uri : Uri.base.resolveUri(uri);
  }

  /// Same approach as [exportStockCsvUrl] -- downloaded by opening the URL
  /// directly rather than fetched here.
  Uri exportConsumptionLogCsvUrl() {
    final uri = _uri('/api/consumption-log/export.csv');
    return uri.hasScheme ? uri : Uri.base.resolveUri(uri);
  }

  /// Sends the raw CSV text as the request body -- matches how the backend
  /// reads it (no multipart parsing needed there) and is the simplest thing
  /// for `package:http` to send after reading a picked file as a string.
  Future<StockImportResult> importStockCsv(String csv) async {
    final res = _checked(
      await http
          .post(_uri('/api/stock/import.csv'), headers: {'content-type': 'text/csv'}, body: csv)
          .timeout(_uploadTimeout),
    );
    return StockImportResult.fromJson(jsonDecode(res.body));
  }

  /// Same approach as [exportStockCsvUrl] -- downloaded by opening the URL
  /// directly (server sets Content-Disposition) rather than fetched here.
  Uri backupDownloadUrl() {
    final uri = _uri('/api/backup');
    return uri.hasScheme ? uri : Uri.base.resolveUri(uri);
  }

  /// Uploads a backup file to replace the live database. Sent as multipart
  /// (unlike [importStockCsv]'s plain body) because the backend reads it via
  /// FastAPI's UploadFile, and the payload is binary, not text.
  Future<void> restoreBackup(List<int> bytes, String filename) async {
    final request = http.MultipartRequest('POST', _uri('/api/backup/restore'))
      ..files.add(http.MultipartFile.fromBytes('file', bytes, filename: filename));
    final streamed = await request.send().timeout(_uploadTimeout);
    _checked(await http.Response.fromStream(streamed));
  }

  Future<AppSettingsData> getSettings() async {
    final res = await _get('/api/settings');
    return AppSettingsData.fromJson(jsonDecode(res.body));
  }

  /// A real PATCH: omitted fields are left alone by the backend, so callers
  /// can change one setting without knowing the others.
  Future<AppSettingsData> updateSettings({int? expiringSoonDays, String? currency}) async {
    final res = await _patch('/api/settings', {
      'expiring_soon_days': ?expiringSoonDays,
      'currency': ?currency,
    });
    return AppSettingsData.fromJson(jsonDecode(res.body));
  }

  Future<List<ShoppingListItem>> listShoppingList() async {
    final res = await _get('/api/shopping-list');
    final list = jsonDecode(res.body) as List;
    return list.map((e) => ShoppingListItem.fromJson(e)).toList();
  }

  Future<ShoppingListItem> createShoppingListItem({
    int? productId,
    String? name,
    double? amount,
    String? unit,
    int? categoryId,
  }) async {
    final payload = <String, dynamic>{
      'product_id': ?productId,
      'name': ?name,
      'amount': ?amount,
      'unit': ?unit,
      'category_id': ?categoryId,
    };
    final res = await _post('/api/shopping-list', payload);
    return ShoppingListItem.fromJson(jsonDecode(res.body));
  }

  Future<ShoppingListItem> updateShoppingListItem(int id, Map<String, dynamic> payload) async {
    final res = await _patch('/api/shopping-list/$id', payload);
    return ShoppingListItem.fromJson(jsonDecode(res.body));
  }

  Future<void> deleteShoppingListItem(int id) async {
    await _delete('/api/shopping-list/$id');
  }

  /// Returns how many done items were removed.
  Future<int> clearDoneShoppingListItems() async {
    final res = await _delete('/api/shopping-list/done');
    return (jsonDecode(res.body) as Map<String, dynamic>)['deleted'] as int;
  }

  /// Queues one item per currently low-stock product that isn't already on
  /// the (open) list -- returns whatever was actually created, which may be
  /// empty if everything low-stock is already queued.
  Future<List<ShoppingListItem>> addLowStockToShoppingList() async {
    final res = await _post('/api/shopping-list/add-low-stock');
    final list = jsonDecode(res.body) as List;
    return list.map((e) => ShoppingListItem.fromJson(e)).toList();
  }

  /// Open Food Facts name search (#337). Each result is a prefill keyed to
  /// [barcode], the code that was scanned, so saving it makes the next scan
  /// resolve locally.
  Future<List<ProductPrefill>> searchOff(String query, String barcode) async {
    final res = await _get('/api/off/search', {'q': query});
    return (jsonDecode(res.body) as List)
        .map((e) => ProductPrefill.fromJson({...e as Map<String, dynamic>, 'barcode': barcode}))
        .toList();
  }

  Future<BarcodeLookupResult> lookupBarcode(String code) async {
    // Deliberately bypasses [_get]: a 404 here is a genuine "no such
    // barcode" answer to act on, not a failure to throw for. Every other
    // non-2xx still becomes an [ApiException] via [_checked] below.
    final res = await http.get(_uri('/api/barcode/$code')).timeout(_timeout);
    if (res.statusCode == 404) {
      return BarcodeLookupResult(source: 'none');
    }
    _checked(res);
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final source = body['source'] as String;
    if (source == 'local') {
      return BarcodeLookupResult(
        source: source,
        localProduct: Product.fromJson(body['product']),
        barcodeAmount: (body['barcode_amount'] as num?)?.toDouble(),
      );
    }
    return BarcodeLookupResult(source: source, prefill: ProductPrefill.fromJson(body['product']));
  }
}
