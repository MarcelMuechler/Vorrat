import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:vorrat/api/client.dart';
import 'package:vorrat/l10n/app_localizations.dart';
import 'package:vorrat/models/models.dart';
import 'package:vorrat/screens/stock_take_screen.dart';
import 'package:vorrat/state/settings_provider.dart';
import 'package:vorrat/state/stock_provider.dart';

class _FakeApi extends ApiClient {
  _FakeApi() : super(SettingsProvider());
  List<Map<String, dynamic>>? sent;

  @override
  Future<List<Location>> listLocations() async => [Location(id: 1, name: 'Fridge'), Location(id: 2, name: 'Pantry')];

  @override
  Future<List<StockItem>> listStock({
    int? locationId, int? productId, String? search, int? expiringWithinDays,
    int? categoryId, int? limit, int? offset,
  }) async => [
        StockItem(id: 1, productId: 7, locationId: 1, amount: 2, productName: 'Milk', status: 'ok'),
        StockItem(id: 2, productId: 7, locationId: 2, amount: 3, productName: 'Milk', status: 'ok'),
      ];

  @override
  Future<void> stockTake(List<Map<String, dynamic>> items) async => sent = items;
}

void main() {
  testWidgets('sends the per-product total: other locations plus the edited one (#336)', (tester) async {
    final api = _FakeApi();
    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<ApiClient>.value(value: api),
        ChangeNotifierProvider<StockProvider>(create: (_) => StockProvider(api)),
      ],
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const StockTakeScreen(),
      ),
    ));
    await tester.pumpAndSettle();

    // Fridge shows 2; the fridge actually holds 1. Pantry's 3 is untouched.
    await tester.enterText(find.byType(TextField), '1');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(api.sent, [
      {'product_id': 7, 'amount': 4.0},
    ]);
  });
}
