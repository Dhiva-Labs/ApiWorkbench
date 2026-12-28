import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:api_workbench/ui/help_tip.dart';

void main() {
  tearDown(() => hoverHelpEnabled.value = true);

  Widget host() => const MaterialApp(
    home: Scaffold(
      body: Column(
        children: [
          HelpTip('Explains the field.', title: 'Field', example: '42'),
          HelpHover(
            'Opens things.',
            title: 'Rail item',
            essential: true,
            child: Text('rail'),
          ),
          HelpHover('Just a badge.', title: 'Badge', child: Text('badge')),
        ],
      ),
    ),
  );

  testWidgets('hover help shows cards and can be turned off', (tester) async {
    await tester.pumpWidget(host());
    expect(find.byIcon(Icons.help_outline), findsOneWidget);
    expect(find.byType(Tooltip), findsNWidgets(3));
    final card = tester.widget<Tooltip>(find.byType(Tooltip).first);
    expect(card.richMessage!.toPlainText(), contains('Field'));
    expect(card.richMessage!.toPlainText(), contains('42'));

    hoverHelpEnabled.value = false;
    await tester.pump();
    expect(find.byIcon(Icons.help_outline), findsNothing);
    // Only the essential rail item keeps a title-only tooltip.
    final left = tester.widgetList<Tooltip>(find.byType(Tooltip)).toList();
    expect(left.map((t) => t.message), ['Rail item']);
    expect(find.text('badge'), findsOneWidget);

    hoverHelpEnabled.value = true;
    await tester.pump();
    expect(find.byIcon(Icons.help_outline), findsOneWidget);
  });

  testWidgets('icon buttons keep their name when hover help is off', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    hoverHelpEnabled.value = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Row(
            children: [
              HelpHover(
                'Remove every message from the log.',
                title: 'Clear the log',
                child: IconButton(
                  icon: const Icon(Icons.delete_sweep_outlined),
                  onPressed: () {},
                ),
              ),
              // A button that names itself is not named twice.
              HelpHover(
                'Put the collection back to this version.',
                title: 'Restore',
                child: IconButton(
                  tooltip: 'Restore',
                  icon: const Icon(Icons.restore),
                  onPressed: () {},
                ),
              ),
            ],
          ),
        ),
      ),
    );
    // A plain tooltip each...
    expect(find.byTooltip('Clear the log'), findsOneWidget);
    expect(find.byTooltip('Restore'), findsOneWidget);
    // ...which is also what a screen reader is given, once per button.
    final spoken = <String>[];
    void collect(SemanticsNode node) {
      if (node.tooltip.isNotEmpty) spoken.add(node.tooltip);
      node.visitChildren((child) {
        collect(child);
        return true;
      });
    }

    collect(tester.getSemantics(find.byType(Scaffold)));
    expect(spoken, ['Clear the log', 'Restore']);
    handle.dispose();
  });
}
