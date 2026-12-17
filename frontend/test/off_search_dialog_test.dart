import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:vorrat/api/client.dart';
import 'package:vorrat/l10n/app_localizations.dart';
import 'package:vorrat/models/models.dart';
import 'package:vorrat/state/settings_provider.dart';
import 'package:vorrat/widgets/off_search_dialog.dart';

class _FakeApi extends ApiClient {
  _FakeApi() : super(SettingsProvider());
  @override
  Future<List<ProductPrefill>> searchOff(String query, String barcode) async => [
        ProductPrefill(barcode: barcode, name: 'Nutella', category: 'Spreads'),
      ];
}

void main() {
  testWidgets('picking a search result returns a prefill keyed to the scanned code (#337)', (tester) async {
    ({ProductPrefill? prefill})? choice;
    await tester.pumpWidget(
      Provider<ApiClient>.value(
        value: _FakeApi(),
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => choice = await OffSearchDialog.show(context, '999'),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'nutella');
    await tester.tap(find.byIcon(Icons.search));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nutella'));
    await tester.pumpAndSettle();

    expect(choice!.prefill!.name, 'Nutella');
    expect(choice!.prefill!.barcode, '999');
  });
}
