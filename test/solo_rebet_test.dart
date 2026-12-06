import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:junko_bodie/audio/audio_engine.dart';
import 'package:junko_bodie/logic/game_phases.dart';
import 'package:junko_bodie/providers/game_provider.dart';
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
