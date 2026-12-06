import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:junko_bodie/logic/bets.dart';
import 'package:junko_bodie/logic/rng.dart';
import 'package:junko_bodie/logic/payouts.dart';
import 'package:junko_bodie/logic/game_phases.dart';
import 'package:junko_bodie/services/user_service.dart';
import 'package:junko_bodie/services/session_history_service.dart';
import 'package:junko_bodie/audio/audio_engine.dart';
import 'package:junko_bodie/models/strategy.dart';

/// GameProvider — State management for the roulette game.
/// Ported from React useGameState.ts hook using the Provider (ChangeNotifier) pattern.
class GameProvider extends ChangeNotifier {
  final UserService _userService = UserService();
  final SessionHistoryService _sessionService = SessionHistoryService();

  // Session-history tracking (mirrors the web's useSessionTracking).
  String? _sessionId;
  bool _sessionStarting = false;
  int _sessionSpinCount = 0;

  double _balance = 0.0;
  Map<String, PlacedBet> _bets = {};
  double _selectedChip = 5.0;
  WheelType _wheelType = WheelType.american;
  GamePhase _phase = GamePhase.betting;
  SpinResult? _currentResult;
  PayoutResult? _lastPayout;
  List<SpinResult> _history = [];

  Map<String, PlacedBet> _lastSpinBets = {};
  final List<Map<String, dynamic>> _betPlacementHistory = [];
  bool _deleteMode = false;
  String? _deleteModeTarget;
  String? _fundError;
  Timer? _fundErrorTimer;
  bool _loading = false;
  bool _isTimerEnabled = true;
  String _tableAppearance = 'classic';
  bool _profileAppearanceLoaded = false;
  bool _appearanceManuallyChanged = false;

  final Map<String, double> _sessionStats = {
    'lastBet': 0.0,
    'lastWin': 0.0,
    'sessionWin': 0.0,
  };

  // Staged Betting (Strategy) state — mirrors the web's useGameState.
  bool _stagedBettingEnabled = false;
  BettingStrategy? _activeStrategy;
  int _currentStageIndex = 0;

  // Getters
  double get balance => _balance;
  Map<String, PlacedBet> get bets => _bets;
  double get selectedChip => _selectedChip;
  WheelType get wheelType => _wheelType;
  GamePhase get phase => _phase;
  SpinResult? get currentResult => _currentResult;
  PayoutResult? get lastPayout => _lastPayout;
  List<SpinResult> get history => _history;
  bool get hasLastSpin => _lastSpinBets.isNotEmpty;
  bool get deleteMode => _deleteMode;
  String? get deleteModeTarget => _deleteModeTarget;
  String? get fundError => _fundError;
  bool get loading => _loading;
  bool get isTimerEnabled => _isTimerEnabled;
  String get tableAppearance => _tableAppearance;
  Map<String, double> get sessionStats => _sessionStats;

  // Staged betting getters
  bool get stagedBettingEnabled => _stagedBettingEnabled;
  BettingStrategy? get activeStrategy => _activeStrategy;
  int get currentStageIndex => _currentStageIndex;

  double get totalBet => _bets.values.fold(0.0, (sum, b) => sum + b.amount);

  GameProvider() {
    _loadHistory();
    _loadTableAppearance();
  }

  Future<void> _loadTableAppearance() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString('table_appearance');
      if (!_profileAppearanceLoaded && !_appearanceManuallyChanged && saved != null &&
          const ['classic', 'modern', 'minimal'].contains(saved)) {
        _tableAppearance = saved;
        notifyListeners();
      }
    } catch (e) {
      debugPrint('GameProvider: Could not load table appearance: $e');
    }
  }

  /// Initialize and fetch the user's latest balance from the backend.
  Future<void> loadProfileBalance() async {
    _loading = true;
    notifyListeners();
    try {
      final profile = await _userService.getProfile();
      _balance = profile.balance;
      _isTimerEnabled = profile.isTimerEnabled;
      _tableAppearance = profile.tableAppearance;
      _profileAppearanceLoaded = true;
    } catch (e) {
      debugPrint('GameProvider: Error loading profile balance: $e');
      // Keep the last known balance; never invent chips the server doesn't have.
      triggerFundError('Could not load your balance. Check your connection.');
    } finally {
      _loading = false;
      notifyListeners();
    }
  }

  Future<void> setTableAppearance(String appearance) async {
    if (!const ['classic', 'modern', 'minimal'].contains(appearance)) return;
    _appearanceManuallyChanged = true;
    _tableAppearance = appearance;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('table_appearance', appearance);
      await _userService.updateProfile(tableAppearance: appearance);
    } catch (e) {
      debugPrint('GameProvider: Could not save table appearance: $e');
    }
  }

  void syncTableAppearanceFromProfile(String appearance) {
    if (!const ['classic', 'modern', 'minimal'].contains(appearance)) return;
    _profileAppearanceLoaded = true;
    if (_tableAppearance == appearance) return;
    _tableAppearance = appearance;
    notifyListeners();
    unawaited(SharedPreferences.getInstance().then<void>((prefs) async {
      await prefs.setString('table_appearance', appearance);
    }));
  }

  // ── Session-history recording ───────────────────────────────────────────
  /// Begin a solo session for analytics/history. Safe to call once on entry.
  Future<void> startGameSession() async {
    if (_sessionId != null || _sessionStarting) return;
    _sessionStarting = true;
    _sessionSpinCount = 0;
    try {
      _sessionId = await _sessionService.createSession(
        sessionType: 'solo',
        startingBankroll: _balance,
      );
    } catch (e) {
      debugPrint('GameProvider: Could not start session: $e');
    } finally {
      _sessionStarting = false;
    }
  }

  /// End the current session (finalizes end_time + profit_loss).
  Future<void> endGameSession() async {
    final id = _sessionId;
    if (id == null) return;
    _sessionId = null; // prevent double-send
    try {
      await _sessionService.endSession(id, endingBankroll: _balance);
    } catch (e) {
      debugPrint('GameProvider: Could not end session: $e');
    }
  }

  void _logSpinToSession(
    double betTotal,
    double netResult,
    double bankrollAfter,
  ) {
    final id = _sessionId;
    if (id == null) return;
    _sessionSpinCount++;
    unawaited(
      _sessionService
          .logSpin(
            id,
            betTotal: betTotal,
            netResult: netResult,
            bankrollAfter: bankrollAfter,
          )
          .catchError((e) => debugPrint('GameProvider: logSpin failed: $e')),
    );
  }

  /// Helper to trigger a temporary funds error.
  /// Auto-hides after 3 seconds, mirroring the web app's Toast component.
  void triggerFundError([String message = 'Insufficient funds for this bet']) {
    _fundError = message;
    soundEngine.playDeniedSound();
    notifyListeners();

    // Auto-clear the toast after a short delay so it doesn't linger on screen.
    _fundErrorTimer?.cancel();
    _fundErrorTimer = Timer(const Duration(seconds: 3), () {
      _fundError = null;
      notifyListeners();
    });
  }

  void setFundError(String? error) {
    // Cancel any pending auto-clear so it doesn't wipe a newer message (or fire
    // after a manual dismissal).
    _fundErrorTimer?.cancel();
    _fundError = error;
    notifyListeners();
  }

  @override
  void dispose() {
    _fundErrorTimer?.cancel();
    super.dispose();
  }

  /// Place a chip on a bet zone.
  void placeBet(String betId) {
    if (_phase != GamePhase.betting) return;

    final definition = Bets.betMap[betId];
    if (definition == null) return;

    if (_balance - totalBet < _selectedChip) {
      triggerFundError();
      return;
    }

    final existing = _bets[betId];
    if (existing != null) {
      _bets[betId] = PlacedBet(
        betId: betId,
        amount: existing.amount + _selectedChip,
        chips: [...existing.chips, _selectedChip],
      );
    } else {
      _bets[betId] = PlacedBet(
        betId: betId,
        amount: _selectedChip,
        chips: [_selectedChip],
      );
    }

    // Chip-placement tick, matching the web's BettingLayout playChipSound().
    soundEngine.playChipSound();

    _betPlacementHistory.add({'betId': betId, 'amount': _selectedChip});
    notifyListeners();
  }

  /// Remove last chip from a bet zone (manual right-click/long-press).
  void removeBet(String betId) {
    if (_phase != GamePhase.betting) return;

    final existing = _bets[betId];
    if (existing == null || existing.chips.isEmpty) return;

    final chips = List<double>.from(existing.chips);
    final removedChip = chips.removeLast();
    final newAmount = existing.amount - removedChip;

    if (chips.isEmpty) {
      _bets.remove(betId);
    } else {
      _bets[betId] = PlacedBet(betId: betId, amount: newAmount, chips: chips);
    }

    if (_deleteMode && _bets.isEmpty) {
      _deleteMode = false;
    }
    notifyListeners();
  }

  /// Clear only the most recently placed chip (Undo).
  void clearLastBet() {
    if (_phase != GamePhase.betting || _betPlacementHistory.isEmpty) return;

    final lastAction = _betPlacementHistory.removeLast();
    final String betId = lastAction['betId'];
    final double amount = lastAction['amount'];

    final existing = _bets[betId];
    if (existing == null) return;

    final chips = List<double>.from(existing.chips);
    final lastChipIndex = chips.lastIndexOf(amount);
    if (lastChipIndex == -1) return;

    chips.removeAt(lastChipIndex);
    final newAmount = existing.amount - amount;

    if (chips.isEmpty) {
      _bets.remove(betId);
    } else {
      _bets[betId] = PlacedBet(betId: betId, amount: newAmount, chips: chips);
    }

    if (_deleteMode && _bets.isEmpty) {
      _deleteMode = false;
    }
    notifyListeners();
  }

  /// Clear all placed bets.
  void clearBets() {
    if (_phase != GamePhase.betting) return;
    _bets.clear();
    _betPlacementHistory.clear();
    _deleteMode = false;
    notifyListeners();
  }

  bool get hasInsideChips => _bets.values.any((bet) => isInsideBet(bet.betId) && bet.chips.isNotEmpty);

  /// Whether every inside chip can be increased by one.
  bool get canIncrementAllChips => _phase == GamePhase.betting && hasInsideChips &&
      totalBet + _bets.values.where((bet) => isInsideBet(bet.betId)).fold<int>(0, (sum, bet) => sum + bet.chips.length)
          <= (_balance);

  /// Adjust every chip and preserve Undo's placement order.
  bool adjustAllChips(int delta) {
    if ((delta != 1 && delta != -1) || (_phase != GamePhase.betting) || !hasInsideChips) return false;
    final next = adjustBetChips(_bets, delta);
    final nextTotal = next.values.fold(0.0, (sum, bet) => sum + bet.amount);
    if (delta == 1 && nextTotal > (_balance)) {
      triggerFundError();
      return false;
    }
    _bets = next;
    for (final entry in _betPlacementHistory) {
      if (isInsideBet(entry['betId'] as String)) {
        entry['amount'] = (entry['amount'] as double) + delta;
      }
    }
    _betPlacementHistory.removeWhere((entry) => (entry['amount'] as double) <= 0);
    if (_bets.isEmpty) _deleteMode = false;
    _deleteModeTarget = null;
    soundEngine.playSwoosh();
    notifyListeners();
    return true;
  }

  /// Double all bets.
  /// Returns false if insufficient funds.
  bool doubleAllBets() {
    if (_phase != GamePhase.betting || _bets.isEmpty) return true;

    final double currentTotal = totalBet;
    final double newTotal = currentTotal * 2;

    if (_balance < newTotal) {
      triggerFundError();
      return false;
    }

    final nextBets = <String, PlacedBet>{};
    _bets.forEach((betId, bet) {
      nextBets[betId] = PlacedBet(
        betId: betId,
        amount: bet.amount * 2,
        chips: bet.chips.map((c) => c * 2).toList(),
      );
    });
    _bets = nextBets;

    // Double the amounts in history
    for (var entry in _betPlacementHistory) {
      entry['amount'] = (entry['amount'] as double) * 2;
    }

    soundEngine.play2XClick();
    notifyListeners();
    return true;
  }

  /// Toggle delete mode.
  void toggleDeleteMode() {
    _deleteMode = !_deleteMode;
    _deleteModeTarget = null;
    notifyListeners();
  }

  void setDeleteModeTarget(String? target) {
    _deleteModeTarget = target;
    notifyListeners();
  }

  /// Pop the last (highest value) chip from a specific bet zone.
  void popLastChip(String betId) {
    if (_phase != GamePhase.betting) return;

    final existing = _bets[betId];
    if (existing == null || existing.chips.isEmpty) return;

    final chips = List<double>.from(existing.chips);
    final removedChip = chips.removeLast();
    final newAmount = existing.amount - removedChip;

    if (chips.isEmpty) {
      _bets.remove(betId);
    } else {
      _bets[betId] = PlacedBet(betId: betId, amount: newAmount, chips: chips);
    }

    soundEngine.playSwoosh();
    if (_deleteMode && _bets.isEmpty) {
      _deleteMode = false;
    }
    notifyListeners();
  }

  /// Clear all chips from a specific bet zone.
  void clearZone(String betId) {
    if (_phase != GamePhase.betting) return;

    _bets.remove(betId);
    soundEngine.playSwoosh();

    if (_deleteMode && _bets.isEmpty) {
      _deleteMode = false;
    }
    notifyListeners();
  }

  /// Re-apply the bets from the previous spin.
  void rebet() {
    if (_phase != GamePhase.betting || _lastSpinBets.isEmpty) return;

    final double lastTotal = _lastSpinBets.values.fold(
      0.0,
      (sum, b) => sum + b.amount,
    );
    if (_balance < lastTotal) {
      triggerFundError('Insufficient funds to re-bet');
      return;
    }

    _bets = Map.from(_lastSpinBets).map(
      (key, value) => MapEntry(
        key,
        PlacedBet(
          betId: value.betId,
          amount: value.amount,
          chips: List.from(value.chips),
        ),
      ),
    );

    _betPlacementHistory.clear();
    _lastSpinBets.forEach((id, bet) {
      for (var c in bet.chips) {
        _betPlacementHistory.add({'betId': id, 'amount': c});
      }
    });

    notifyListeners();
  }

  /// Set the phase.
  void setPhase(GamePhase nextPhase) {
    _phase = nextPhase;
    notifyListeners();
  }

  /// Set wheel type.
  void setWheelType(WheelType type) {
    _wheelType = type;
    notifyListeners();
  }

  /// Set selected chip denomination.
  void setSelectedChip(double value) {
    _selectedChip = value;
    notifyListeners();
  }

  /// Toggle or update the betting timer enabled status locally
  void setTimerEnabled(bool enabled) {
    _isTimerEnabled = enabled;
    notifyListeners();
  }

  /// Execute a spin. Returns the result for animation purposes.
  ///
  /// Spins even when no bets are placed (the auto-timeout path always spins,
  /// matching the web app — an empty-bet spin just yields a $0 payout).
  Future<SpinResult?> executeSpin() async {
    // Only one spin per round: ignore repeated taps / timer races once the
    // wheel is already spinning, so the bet is never deducted twice.
    if (_phase != GamePhase.betting && _phase != GamePhase.locked) return null;

    final double betTotal = totalBet;
    // A no-wager spin leaves the last wager available for Rebet.
    if (betTotal > 0) {
      _lastSpinBets = _bets.map(
        (key, value) => MapEntry(
          key,
          PlacedBet(
            betId: value.betId,
            amount: value.amount,
            chips: List.from(value.chips),
          ),
        ),
      );
    }

    _balance -= betTotal;
    _phase = GamePhase.spinning;
    _deleteMode = false;

    // Compute the spin result up-front so the wheel animation can begin
    // immediately. Mirrors the web app's useGameState.executeSpin order.
    final result = RNG.spinWheel(wheelType: _wheelType);
    _currentResult = result;
    notifyListeners();

    // Sync deduction with server in the background — do not block the spin
    // animation on the network round-trip.
    unawaited(
      _userService
          .updateBalance(amount: betTotal, action: 'decrement')
          .catchError((e) {
            debugPrint(
              'GameProvider: Error decrementing balance on server: $e',
            );
            return _balance;
          }),
    );

    return result;
  }

  /// Called when spin animation completes. Resolves payouts.
  Future<void> resolveResult() async {
    final result = _currentResult;
    if (_phase != GamePhase.spinning || result == null) return;

    final betList = _bets.values.toList();
    final payout = Payouts.calculatePayouts(betList, result);
    final double spinBetTotal = betList.fold(0.0, (sum, b) => sum + b.amount);
    final double winAmount = payout.totalReturned - spinBetTotal;

    _phase = GamePhase.result;
    _lastPayout = payout;
    _balance += payout.totalReturned;
    _sessionStats['lastBet'] = spinBetTotal;
    _sessionStats['lastWin'] = winAmount;
    _sessionStats['sessionWin'] =
        (_sessionStats['sessionWin'] ?? 0.0) + winAmount;
    _history.insert(0, result);
    if (_history.length > 25) {
      _history = _history.sublist(0, 25);
    }
    notifyListeners();

    // Sync payout/return with server in the background
    if (payout.totalReturned > 0) {
      unawaited(
        _userService
            .updateBalance(amount: payout.totalReturned, action: 'increment')
            .catchError((e) {
              debugPrint(
                'GameProvider: Error incrementing balance on server: $e',
              );
              return _balance;
            }),
      );
    }

    // Record this spin in the session history (net result + balance after).
    _logSpinToSession(spinBetTotal, winAmount, _balance);

    // Play sounds
    if (winAmount > 0) {
      soundEngine.playWinSound();
    } else if (spinBetTotal > 0) {
      soundEngine.playLossSound();
    }

    await _saveHistory();
  }

  /// Move back to betting phase after result display.
  void startNewRound() {
    _phase = GamePhase.betting;
    _bets.clear();
    _betPlacementHistory.clear();
    _currentResult = null;
    _lastPayout = null;
    _deleteMode = false;
    notifyListeners();
  }

  void resetSessionStats() {
    _sessionStats['lastBet'] = 0.0;
    _sessionStats['lastWin'] = 0.0;
    _sessionStats['sessionWin'] = 0.0;
    notifyListeners();
  }

  /// Apply a bankroll without counting the adjustment as session winnings.
  void applyBankroll(double amount) {
    if (_phase != GamePhase.betting || !amount.isFinite || amount <= 0 ||
        amount > 9007199254740991 || amount != amount.truncateToDouble()) return;
    final hadSession = _sessionId != null;
    // endGameSession captures the old balance before its first await.
    final ending = hadSession ? endGameSession() : Future<void>.value();
    setBalance(amount);
    resetSessionStats();
    if (hadSession) unawaited(ending.then((_) => startGameSession()));
  }

  /// Set the live game balance directly and sync it to the server.
  /// Mirrors the web app's `setBalance` — used by the settings modal's
  /// "Reset Account Balance" action so the player's chips update immediately.
  void setBalance(double amount) {
    _balance = amount;
    notifyListeners();

    // Sync the new balance with the server in the background. Using the 'set'
    // action so the server matches the live balance exactly.
    unawaited(
      _userService
          .updateBalance(amount: amount, action: 'set')
          .catchError((e) {
            debugPrint('GameProvider: Error setting balance on server: $e');
            return _balance;
          }),
    );
  }

  // ── Staged Betting (Strategy) ───────────────────────────────────────────

  void setStagedBettingEnabled(bool enabled) {
    _stagedBettingEnabled = enabled;
    notifyListeners();
  }

  void setActiveStrategy(BettingStrategy? strategy) {
    _activeStrategy = strategy;
    notifyListeners();
  }

  void setCurrentStageIndex(int index) {
    _currentStageIndex = index;
    notifyListeners();
  }

  /// Apply the predefined bets for a strategy stage, replacing current bets.
  /// Mirrors the web's useGameState.applyStageBets.
  void applyStageBets(List<StageBet> stageBets) {
    if (_phase != GamePhase.betting) return;

    final double stageTotal = stageBets.fold(
      0.0,
      (sum, b) => sum + b.amount.toDouble(),
    );
    if (_balance < stageTotal) {
      triggerFundError('Insufficient funds for this stage');
      return;
    }

    final next = <String, PlacedBet>{};
    _betPlacementHistory.clear();
    for (final b in stageBets) {
      final amount = b.amount.toDouble();
      next[b.position] = PlacedBet(
        betId: b.position,
        amount: amount,
        chips: [amount],
        playerInitial: 'S',
      );
      _betPlacementHistory.add({'betId': b.position, 'amount': amount});
    }
    _bets = next;

    soundEngine.playSwoosh();
    notifyListeners();
  }

  // Helper storage operations
  Future<void> _loadHistory() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString('roulette_history');
      if (saved != null) {
        final List<dynamic> decoded = jsonDecode(saved);
        _history = decoded
            .map(
              (item) => SpinResult(
                id: item['id'] ?? '',
                number: item['number'] ?? 0,
                displayNumber: item['displayNumber'] ?? '',
                color: item['color'] ?? '',
                parity: item['parity'] ?? '',
                dozen: item['dozen'] ?? '',
                column: item['column'] ?? '',
                half: item['half'] ?? '',
              ),
            )
            .toList();
      }
    } catch (e) {
      debugPrint('GameProvider: Error loading history: $e');
    }
  }

  Future<void> _saveHistory() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final encoded = jsonEncode(
        _history
            .map(
              (item) => {
                'id': item.id,
                'number': item.number,
                'displayNumber': item.displayNumber,
                'color': item.color,
                'parity': item.parity,
                'dozen': item.dozen,
                'column': item.column,
                'half': item.half,
              },
            )
            .toList(),
      );
      await prefs.setString('roulette_history', encoded);
    } catch (e) {
      debugPrint('GameProvider: Error saving history: $e');
    }
  }
}
