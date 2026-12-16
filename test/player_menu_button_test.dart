import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xue_hua_navite_video_player/src/ui/widgets/player_menu_button.dart';
import 'package:xue_hua_navite_video_player/xue_hua_navite_video_player.dart';

void main() {
  group('PlayerMenuButton', () {
    Future<void> pumpMenuHarness(
      WidgetTester tester, {
      required VideoPlayerTheme theme,
      required IconData icon,
      required ValueChanged<String> onSelected,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(extensions: <ThemeExtension<dynamic>>[theme]),
          home: Scaffold(
            body: Center(
              child: PlayerMenuButton(
                icon: icon,
                tooltip: 'Playback Speed',
                menuBuilder: (context, hideMenu) => Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    PlayerMenuOptionTile(
                      label: '1.0x',
                      selected: true,
                      showDivider: true,
                      onTap: () {
                        onSelected('1.0x');
                        hideMenu();
                      },
                    ),
                    PlayerMenuOptionTile(
                      label: '1.5x',
                      selected: false,
                      onTap: () {
                        onSelected('1.5x');
                        hideMenu();
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('opens popup menu and dismisses on selection under Material theme', (
      WidgetTester tester,
    ) async {
      String? selected;

      await pumpMenuHarness(
        tester,
        theme: const VideoPlayerTheme.material(),
        icon: Icons.speed_rounded,
        onSelected: (value) => selected = value,
      );

      expect(find.byIcon(Icons.speed_rounded), findsOneWidget);
      expect(find.text('1.0x'), findsNothing);
      expect(find.text('1.5x'), findsNothing);

      await tester.tap(find.byIcon(Icons.speed_rounded));
      await tester.pumpAndSettle();

      expect(find.byType(ListTile), findsNWidgets(2));
      expect(find.text('1.0x'), findsOneWidget);
      expect(find.text('1.5x'), findsOneWidget);
      expect(find.byIcon(Icons.check), findsOneWidget);

      await tester.tap(find.text('1.5x'));
      await tester.pumpAndSettle();

      expect(selected, '1.5x');
      expect(find.text('1.0x'), findsNothing);
      expect(find.text('1.5x'), findsNothing);
    });

    testWidgets('opens popup menu and dismisses on selection under Cupertino theme', (
      WidgetTester tester,
    ) async {
      String? selected;

      await pumpMenuHarness(
        tester,
        theme: const VideoPlayerTheme.cupertino(),
        icon: CupertinoIcons.speedometer,
        onSelected: (value) => selected = value,
      );

      expect(find.byIcon(CupertinoIcons.speedometer), findsOneWidget);
      expect(find.text('1.0x'), findsNothing);
      expect(find.text('1.5x'), findsNothing);

      await tester.tap(find.byIcon(CupertinoIcons.speedometer));
      await tester.pumpAndSettle();

      expect(find.byType(ListTile), findsNothing);
      expect(find.text('1.0x'), findsOneWidget);
      expect(find.text('1.5x'), findsOneWidget);
      expect(find.byIcon(CupertinoIcons.checkmark_alt), findsOneWidget);

      await tester.tap(find.text('1.5x'));
      await tester.pumpAndSettle();

      expect(selected, '1.5x');
      expect(find.text('1.0x'), findsNothing);
      expect(find.text('1.5x'), findsNothing);
    });
  });
}
