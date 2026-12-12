import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:junko_bodie/audio/audio_engine.dart';
import 'package:junko_bodie/logic/game_phases.dart';
import 'package:junko_bodie/logic/racetrack.dart';
import 'package:junko_bodie/logic/rng.dart';
import 'package:junko_bodie/providers/game_provider.dart';
import 'package:junko_bodie/widgets/racetrack_overlay.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const audioChannel = 'xyz.luan/audioplayers';
    for (final channel in [
      '$audioChannel.global',
      '$audioChannel.global/events',
      'flutter_tts',
    ]) {
      messenger.setMockMethodCallHandler(
        MethodChannel(channel),
        (_) async => null,
      );
    }
    messenger.setMockMethodCallHandler(const MethodChannel(audioChannel), (
      call,
    ) async {
      if (call.method == 'create') {
        final id = call.arguments['playerId'];
        messenger.setMockMethodCallHandler(
          MethodChannel('$audioChannel/events/$id'),
          (_) async => null,
        );
      }
      return null;
    });
    await soundEngine.setEnabled(false);
    await Supabase.initialize(
      url: 'http://localhost:54321',
      anonKey: 'test-key',
      authOptions: const FlutterAuthClientOptions(
        autoRefreshToken: false,
        detectSessionInUri: false,
      ),
    );
  });

  tearDownAll(() => Supabase.instance.dispose());

  test('racetrack uses the same wheel order and weighted presets as web', () {
    final american = Racetrack.presets(WheelType.american);
    final european = Racetrack.presets(WheelType.european);
    expect(american.map((p) => p.chipCount), [10, 10, 11, 10]);
    expect(european.map((p) => p.chipCount), [9, 6, 5, 4]);
    expect(european.map((p) => p.pockets.length), [17, 12, 8, 7]);
    expect(
      european.first.legs
          .where((leg) => leg.chips == 2)
          .map((leg) => leg.betId),
      ['trio-0-2-3', 'corner-25-26-28-29'],
    );
    expect(Racetrack.arc(WheelType.american, 0, before: 2, count: 5), [
      14,
      2,
      0,
      28,
      9,
    ]);
    expect(Racetrack.arc(WheelType.european, 26, count: 3), [26, 0, 32]);
    expect(Racetrack.arc(WheelType.european, 37, count: 3), isEmpty);
  });

  test(
    'grouped wagers are atomic, undoable and compatible with Rebet',
    () async {
      final game = GameProvider();
      addTearDown(game.dispose);
      game.setBalance(30);
      game.setSelectedChip(1);
      game.placeBet('straight-9');
      final green = Racetrack.presets(WheelType.american).first;
      expect(game.placeWager(green.legs, units: 3), false);
      expect(game.totalBet, 1);
      expect(game.placeWager(green.legs, units: 2), true);
      expect(game.bets['straight-9']!.chips, [1, 1, 1]);
      expect(game.totalBet, 21);
      game.setWheelType(WheelType.european);
      expect(game.wheelType, WheelType.american);
      game.removeBet('straight-9');
      game.clearLastBet();
      expect(game.bets.keys, ['straight-9']);
      expect(game.totalBet, 1);

      game.setWheelType(WheelType.european);
      final voisins = Racetrack.presets(WheelType.european).first;
      expect(game.placeWager(voisins.legs), true);
      expect(game.bets['trio-0-2-3']!.chips, [1, 1]);
      game.setPhase(GamePhase.locked);
      expect(game.placeWager(voisins.legs), false);
      await game.executeSpin();
      await game.resolveResult();
      expect(game.lastPayout!.totalWagered, 10);
      game.startNewRound();
      game.setWheelType(WheelType.american);
      game.rebet();
      expect(game.bets, isEmpty);
      game.setWheelType(WheelType.european);
      game.rebet();
      expect(game.totalBet, 10);
      expect(game.doubleAllBets(), true);
      game.clearLastBet();
      expect(game.totalBet, 2);
      expect(game.bets.keys, ['straight-9']);
    },
  );

  testWidgets(
    'compact landscape racetrack stays usable and closes on Spin or lock',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(568, 320));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final game = GameProvider();
      addTearDown(game.dispose);
      final seconds = ValueNotifier<int>(17);
      addTearDown(seconds.dispose);
      var chipsPerBet = 1;
      game.setBalance(100);
      game.setSelectedChip(1);
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => RacetrackOverlay.show(
                  context,
                  game,
                  seconds,
                  initialChipsPerBet: chipsPerBet,
                  onChipsPerBetChanged: (value) => chipsPerBet = value,
                ),
                child: const Text('Open racetrack'),
              ),
            ),
          ),
        ),
      );

      Future<void> open() async {
        await tester.tap(find.text('Open racetrack'));
        await tester.pumpAndSettle();
      }

      await open();
      expect(find.text('American Racetrack'), findsOneWidget);
      expect(find.text('17s to bet', findRichText: true), findsOneWidget);
      seconds.value = 4;
      await tester.pumpAndSettle();
      expect(find.text('4s to bet', findRichText: true), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('racetrack-pocket-0')));
      await tester.pumpAndSettle();
      expect(game.bets['straight-0']!.chips, [1]);

      final custom = find.text('Custom');
      await tester.ensureVisible(custom);
      await tester.tap(custom);
      await tester.pumpAndSettle();
      final doubleZero = find.byKey(const ValueKey('racetrack-pocket-37'));
      await tester.ensureVisible(doubleZero);
      await tester.tap(doubleZero);
      await tester.pumpAndSettle();
      expect(game.totalBet, 1);
      final placeCustom = find.text('Place \$1 wager');
      await tester.ensureVisible(placeCustom);
      await tester.tap(placeCustom);
      await tester.pumpAndSettle();
      expect(game.bets['straight-00']!.chips, [1]);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(game.bets.keys, ['straight-0']);

      final moreChips = find.byTooltip('Increase chips per bet');
      await tester.ensureVisible(moreChips);
      await tester.tap(moreChips);
      await tester.pumpAndSettle();
      expect(find.text('\$2 per straight-up bet'), findsOneWidget);

      final straightUp = find.text('Straight Up');
      await tester.ensureVisible(straightUp);
      await tester.tap(straightUp);
      await tester.pumpAndSettle();
      final zero = find.byKey(const ValueKey('racetrack-pocket-0'));
      await tester.ensureVisible(zero);
      await tester.tap(zero);
      await tester.pumpAndSettle();
      expect(game.bets['straight-0']!.chips, [1, 1, 1]);
      expect(find.text('Pocket 0 · 2 × \$1 = \$2 placed'), findsOneWidget);

      await tester.tap(find.text('+1'));
      await tester.pumpAndSettle();
      expect(game.bets['straight-0']!.chips, [2, 2, 2]);
      await tester.tap(find.text('−1'));
      await tester.pumpAndSettle();
      expect(game.bets['straight-0']!.chips, [1, 1, 1]);

      await tester.tap(find.text('X'));
      await tester.pumpAndSettle();
      await tester.tap(zero);
      await tester.pumpAndSettle();
      expect(game.bets['straight-0']!.chips, [1, 1]);
      await tester.tap(zero);
      await tester.pumpAndSettle();
      expect(game.bets['straight-0']!.chips, [1]);
      await tester.tap(find.text('X OFF'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Close racetrack'));
      await tester.pumpAndSettle();
      expect(game.totalBet, 1);

      game.setWheelType(WheelType.european);
      await open();
      expect(find.text('European Racetrack'), findsOneWidget);
      expect(find.text('\$2 per straight-up bet'), findsOneWidget);
      expect(find.byKey(const ValueKey('racetrack-pocket-37')), findsNothing);
      await tester.tap(find.text('Spin'));
      await tester.pumpAndSettle();
      expect(game.phase, GamePhase.spinning);
      expect(find.byType(RacetrackOverlay), findsNothing);
      await tester.runAsync(() => game.resolveResult());
      game.startNewRound();
      await open();
      game.setPhase(GamePhase.locked);
      await tester.pumpAndSettle();
      expect(find.byType(RacetrackOverlay), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('practice spins settle without replacing the last real wager', () async {
    final game = GameProvider();
    addTearDown(game.dispose);
    game.setBalance(1000);

    Future<void> finishRound() async {
      expect(await game.executeSpin(), isNotNull);
      await game.resolveResult();
      expect(game.phase, GamePhase.result);
      game.startNewRound();
    }

    await finishRound();
    expect(game.hasLastSpin, isFalse);

    game.setSelectedChip(10);
    game.placeBet('red');
    await finishRound();
    expect(game.hasLastSpin, isTrue);

    final balance = game.balance;
    final historyLength = game.history.length;
    final emptySpin = await game.executeSpin();
    final publishedResults = <(GamePhase, double?, double?, String)>[];
    void recordResult() {
      publishedResults.add((
        game.phase,
        game.lastPayout?.totalWagered,
        game.sessionStats['lastBet'],
        game.history.first.id,
      ));
    }

    game.addListener(recordResult);
    await game.resolveResult();
    await game.resolveResult();
    game.removeListener(recordResult);
    expect(publishedResults, [(GamePhase.result, 0.0, 0.0, emptySpin!.id)]);
    expect(game.history.length, historyLength + 1);
    expect(game.balance, balance);

    game.startNewRound();
    game.rebet();
    expect(game.bets['red']?.chips, [10.0]);

    game.clearBets();
    game.setSelectedChip(5);
    game.placeBet('black');
    await finishRound();
    game.rebet();
    expect(game.bets.keys, ['black']);
    expect(game.totalBet, 5);
  });
}
