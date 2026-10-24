import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gba_emu/emulator/cheats.dart';
import 'package:gba_emu/ui/cheats_screen.dart';

void main() {
  // Pumps the screen and records every CheatList reported through onChanged.
  Future<List<CheatList>> pump(WidgetTester tester, CheatList initial) async {
    final changes = <CheatList>[];
    await tester.pumpWidget(MaterialApp(
      home: CheatsScreen(
        list: initial,
        title: 'Cheats — Test',
        onChanged: changes.add,
      ),
    ));
    return changes;
  }

  testWidgets('empty state invites adding a cheat', (tester) async {
    await pump(tester, CheatList.empty());
    expect(find.text('No cheats yet'), findsOneWidget);
    expect(find.widgetWithText(FloatingActionButton, 'Add cheat'), findsOneWidget);
  });

  testWidgets('adding a cheat normalises codes and reports the change',
      (tester) async {
    final changes = await pump(tester, CheatList.empty());

    await tester.tap(find.widgetWithText(FloatingActionButton, 'Add cheat'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).at(0), 'Infinite HP');
    await tester.enterText(find.byType(TextField).at(1), '83000f0a 0063');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();

    expect(changes, hasLength(1));
    expect(changes.last.cheats.single.name, 'Infinite HP');
    expect(changes.last.cheats.single.codes, ['83000F0A 0063']);
    expect(changes.last.cheats.single.enabled, isTrue);
    // And it now renders in the list.
    expect(find.text('Infinite HP'), findsOneWidget);
  });

  testWidgets('toggling a cheat off reports enabled=false', (tester) async {
    final changes = await pump(
        tester,
        CheatList([Cheat(name: 'HP', codes: ['1111'], enabled: true)]));

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    expect(changes.last.cheats.single.enabled, isFalse);
  });

  testWidgets('deleting a cheat removes it and offers undo', (tester) async {
    final changes = await pump(
        tester,
        CheatList([Cheat(name: 'HP', codes: ['1111'], enabled: true)]));

    await tester.tap(find.byTooltip('Delete'));
    await tester.pumpAndSettle();

    expect(changes.last.cheats, isEmpty);
    expect(find.text('Deleted "HP"'), findsOneWidget);

    await tester.tap(find.widgetWithText(SnackBarAction, 'Undo'));
    await tester.pumpAndSettle();
    expect(changes.last.cheats.single.name, 'HP');
  });

  testWidgets('the delete snackbar auto-dismisses (does not linger)',
      (tester) async {
    await pump(tester,
        CheatList([Cheat(name: 'HP', codes: ['1111'], enabled: true)]));

    await tester.tap(find.byTooltip('Delete'));
    await tester.pump(); // show
    await tester.pump(const Duration(milliseconds: 300)); // entrance
    expect(find.text('Deleted "HP"'), findsOneWidget);

    await tester.pump(const Duration(seconds: 4)); // our close timer fires
    await tester.pumpAndSettle(); // exit animation
    expect(find.text('Deleted "HP"'), findsNothing);
  });
}
