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

typedef _ChipPlacement = ({String betId, double amount, Object action});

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
  final List<_ChipPlacement> _betPlacementHistory = [];
  List<_ChipPlacement> _lastSpinPlacements = [];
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

  /// Place one chip on the table using the same board as the racetrack.
  void placeBet(String betId) => placeWager([(betId: betId, chips: 1)]);

  /// Place a wager as a single action after checking every part and its total.
  bool placeWager(List<BetChipCount> legs, {int units = 1}) {
    if (_phase != GamePhase.betting || legs.isEmpty || units < 1 || units > 10 ||
        !_selectedChip.isFinite || _selectedChip <= 0) {
      return false;
    }

    var chipCount = 0;
    for (final leg in legs) {
      if (!Bets.supportsWheel(leg.betId, _wheelType) || leg.chips <= 0) return false;
      chipCount += leg.chips * units;
    }
    final cost = chipCount * _selectedChip;
    if (cost > _balance - totalBet) {
      triggerFundError();
      return false;
    }

    final action = Object();
    for (final leg in legs) {
      _appendChips(leg.betId, List.filled(leg.chips * units, _selectedChip), action);
    }
    if (chipCount == 1) {
      soundEngine.playChipSound();
    } else {
      soundEngine.playSwoosh();
    }
    notifyListeners();
    return true;
  }

  void _appendChips(String betId, List<double> chips, Object action, {String? playerInitial}) {
    final existing = _bets[betId];
    _bets[betId] = PlacedBet(
      betId: betId,
      amount: chips.fold(existing?.amount ?? 0.0, (sum, chip) => sum + chip),
      chips: [...?existing?.chips, ...chips],
      customColor: existing?.customColor,
      playerInitial: existing?.playerInitial ?? playerInitial,
    );
    _betPlacementHistory.addAll(chips.map((amount) => (betId: betId, amount: amount, action: action)));
  }

  void _removeTopChip(String betId) {
    final bet = _bets[betId]!;
    if (bet.chips.length == 1) {
      _bets.remove(betId);
    } else {
      _bets[betId] = PlacedBet(
        betId: betId,
        amount: bet.amount - bet.chips.last,
        chips: bet.chips.sublist(0, bet.chips.length - 1),
        customColor: bet.customColor,
        playerInitial: bet.playerInitial,
      );
    }
    if (_bets.isEmpty) _deleteMode = false;
  }

  /// Remove one chip from a specific zone and from its original undo group.
  void removeBet(String betId) {
    if (_phase != GamePhase.betting) return;
    final index = _betPlacementHistory.lastIndexWhere((chip) => chip.betId == betId);
    if (index < 0) return;
    _betPlacementHistory.removeAt(index);
    _removeTopChip(betId);
    notifyListeners();
  }

  /// Undo the most recent placement, including grouped racetrack wagers.
  void clearLastBet() {
    if (_phase != GamePhase.betting || _betPlacementHistory.isEmpty) return;
    final action = _betPlacementHistory.last.action;
    do {
      _removeTopChip(_betPlacementHistory.removeLast().betId);
    } while (_betPlacementHistory.isNotEmpty && _betPlacementHistory.last.action == action);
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
    for (var i = 0; i < _betPlacementHistory.length; i++) {
      final chip = _betPlacementHistory[i];
      if (isInsideBet(chip.betId)) {
        _betPlacementHistory[i] = (betId: chip.betId, amount: chip.amount + delta, action: chip.action);
      }
    }
    _betPlacementHistory.removeWhere((chip) => chip.amount <= 0);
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
        customColor: bet.customColor,
        playerInitial: bet.playerInitial,
      );
    });
    _bets = nextBets;

    // Double the amounts in history
    for (var i = 0; i < _betPlacementHistory.length; i++) {
      final chip = _betPlacementHistory[i];
      _betPlacementHistory[i] = (betId: chip.betId, amount: chip.amount * 2, action: chip.action);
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

  /// Pop the top chip from a bet zone.
  void popLastChip(String betId) {
    if (_phase != GamePhase.betting || !_bets.containsKey(betId)) return;
    removeBet(betId);
    soundEngine.playSwoosh();
  }

  /// Clear all chips from a specific bet zone.
  void clearZone(String betId) {
    if (_phase != GamePhase.betting) return;

    _bets.remove(betId);
    _betPlacementHistory.removeWhere((chip) => chip.betId == betId);
    soundEngine.playSwoosh();

    if (_deleteMode && _bets.isEmpty) {
      _deleteMode = false;
    }
    notifyListeners();
  }

  /// Re-apply the bets from the previous spin.
  void rebet() {
    if (_phase != GamePhase.betting || _lastSpinBets.isEmpty) return;
    if (_lastSpinBets.keys.any((id) => !Bets.supportsWheel(id, _wheelType))) {
      triggerFundError('The previous wager contains bets unavailable on this wheel');
      return;
    }

    final double lastTotal = _lastSpinBets.values.fold(
      0.0,
      (sum, b) => sum + b.amount,
    );
    if (_balance < lastTotal) {
      triggerFundError('Insufficient funds to re-bet');
      return;
    }

    _bets = _copyBets(_lastSpinBets);
    _betPlacementHistory
      ..clear()
      ..addAll(_lastSpinPlacements);
    notifyListeners();
  }

  Map<String, PlacedBet> _copyBets(Map<String, PlacedBet> source) => source.map(
    (id, bet) => MapEntry(id, PlacedBet(
      betId: id,
      amount: bet.amount,
      chips: List.of(bet.chips),
      customColor: bet.customColor,
      playerInitial: bet.playerInitial,
    )),
  );

  /// Set the phase.
  void setPhase(GamePhase nextPhase) {
    _phase = nextPhase;
    notifyListeners();
  }

  /// Set wheel type.
  void setWheelType(WheelType type) {
    if (_phase != GamePhase.betting || type == _wheelType) return;
    if (_bets.keys.any((id) => !Bets.supportsWheel(id, type))) {
      triggerFundError('Remove wheel-specific bets before switching wheels');
      return;
    }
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
    if (betTotal > _balance) {
      _phase = GamePhase.betting;
      triggerFundError();
      return null;
    }

    // A no-wager spin leaves the last wager available for Rebet.
    if (betTotal > 0) {
      _lastSpinBets = _copyBets(_bets);
      _lastSpinPlacements = List.of(_betPlacementHistory);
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
    if (betTotal > 0) {
      unawaited(
        _userService
            .updateBalance(amount: betTotal, action: 'decrement')
            .catchError((e) {
              debugPrint('GameProvider: Error decrementing balance on server: $e');
              return _balance;
            }),
      );
    }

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
    if (stageBets.any((bet) => !Bets.supportsWheel(bet.position, _wheelType) ||
        !bet.amount.isFinite || bet.amount <= 0)) {
      triggerFundError('This strategy stage contains an unavailable bet');
      return;
    }

    final double stageTotal = stageBets.fold(
      0.0,
      (sum, b) => sum + b.amount.toDouble(),
    );
    if (_balance < stageTotal) {
      triggerFundError('Insufficient funds for this stage');
      return;
    }

    _bets.clear();
    _betPlacementHistory.clear();
    for (final bet in stageBets) {
      _appendChips(bet.position, [bet.amount.toDouble()], Object(), playerInitial: 'S');
    }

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
