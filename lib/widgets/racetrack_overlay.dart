import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:junko_bodie/audio/audio_engine.dart';
import 'package:junko_bodie/config/theme.dart';
import 'package:junko_bodie/logic/bets.dart';
import 'package:junko_bodie/logic/game_phases.dart';
import 'package:junko_bodie/logic/racetrack.dart';
import 'package:junko_bodie/logic/rng.dart';
import 'package:junko_bodie/providers/game_provider.dart';
import 'package:junko_bodie/widgets/chip_tray.dart';

enum _BetMode { presets, straight, neighbors, half, custom }

class RacetrackOverlay extends StatefulWidget {
  const RacetrackOverlay({
    super.key,
    required this.game,
    required this.betTime,
    this.initialChipsPerBet = 1,
    this.onChipsPerBetChanged,
  });

  final GameProvider game;
  final ValueListenable<int> betTime;
  final int initialChipsPerBet;
  final ValueChanged<int>? onChipsPerBetChanged;

  static Future<void> show(
    BuildContext context,
    GameProvider game,
    ValueListenable<int> betTime, {
    int initialChipsPerBet = 1,
    ValueChanged<int>? onChipsPerBetChanged,
  }) {
    return showGeneralDialog<void>(
      context: context,
      barrierDismissible: false,
      barrierColor: AppColors.overlay,
      transitionDuration: const Duration(milliseconds: 150),
      pageBuilder: (_, _, _) => RacetrackOverlay(
        game: game,
        betTime: betTime,
        initialChipsPerBet: initialChipsPerBet,
        onChipsPerBetChanged: onChipsPerBetChanged,
      ),
    );
  }

  @override
  State<RacetrackOverlay> createState() => _RacetrackOverlayState();
}

class _RacetrackOverlayState extends State<RacetrackOverlay> {
  static const _felt = Color(0xFF081A15);
  static const _lightFelt = Color(0xFF143D30);
  static const _cream = Color(0xFFF5EDD5);
  static const _wagerChipSize = 30.0;
  static const _wood = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [Color(0xFF4A2F1F), Color(0xFF26170F)],
  );

  final _trackScroll = ScrollController();
  final _custom = <int>{};
  List<int> _preview = [];
  _BetMode _mode = _BetMode.presets;
  int _neighbors = 2;
  late int _units = widget.initialChipsPerBet;
  String? _notice;
  bool _closing = false;

  GameProvider get _game => widget.game;
  bool get _american => _game.wheelType == WheelType.american;
  int get _halfSize => _american ? 19 : 18;
  double get _unitPrice => _units * _game.selectedChip;

  @override
  void initState() {
    super.initState();
    _game.addListener(_closeWhenBettingEnds);
    // A countdown can expire between tapping the header and mounting the route.
    if (_game.phase != GamePhase.betting) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _closeWhenBettingEnds(),
      );
    }
  }

  @override
  void dispose() {
    _game.removeListener(_closeWhenBettingEnds);
    _trackScroll.dispose();
    super.dispose();
  }

  void _closeWhenBettingEnds() {
    if (_game.phase != GamePhase.betting) _close();
  }

  void _close() {
    if (!mounted || _closing || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    _closing = true;
    Navigator.of(context).pop();
  }

  void _spin() {
    soundEngine.playSpinClick();
    unawaited(_game.executeSpin());
  }

  void _selectMode(_BetMode mode) {
    if (mode == _mode) return;
    setState(() {
      _mode = mode;
      _custom.clear();
      _preview = [];
      _notice = null;
    });
  }

  void _place(List<BetChipCount> legs, List<int> pockets, String label) {
    if (_game.deleteMode) return;
    final added = _game.placeWager(legs, units: _units);
    final chipCount =
        legs.fold<int>(0, (total, leg) => total + leg.chips) * _units;
    final cost = chipCount * _game.selectedChip;
    final breakdown = chipCount > 1
        ? '$chipCount × ${_money(_game.selectedChip)} = '
        : '';
    if (added && _game.fundError != null) _game.setFundError(null);
    setState(() {
      _preview = pockets;
      _notice = added ? '$label · $breakdown${_money(cost)} placed' : null;
      if (added && _mode == _BetMode.custom) _custom.clear();
    });
  }

  void _tapPocket(int pocket) {
    if (_game.phase != GamePhase.betting) return;
    if (_game.deleteMode) {
      final betId = Racetrack.straightBetId(pocket);
      if (_game.bets.containsKey(betId)) {
        _editBoard(() => _game.popLastChip(betId));
      }
      return;
    }
    if (_mode == _BetMode.custom) {
      setState(() {
        if (!_custom.add(pocket)) _custom.remove(pocket);
        _notice = null;
      });
      return;
    }
    final pockets = switch (_mode) {
      _BetMode.neighbors => Racetrack.arc(
        _game.wheelType,
        pocket,
        before: _neighbors,
        count: _neighbors * 2 + 1,
      ),
      _BetMode.half => Racetrack.arc(_game.wheelType, pocket, count: _halfSize),
      _ => [pocket],
    };
    final label = pockets.length == 1
        ? 'Pocket ${RNG.getDisplayNumber(pocket)}'
        : '${pockets.length} pockets';
    _place(Racetrack.straightUp(pockets), pockets, label);
  }

  void _editBoard(VoidCallback action) {
    action();
    setState(() {
      _notice = null;
      _preview = [];
    });
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: _felt,
      child: SafeArea(
        child: ListenableBuilder(
          listenable: _game,
          builder: (context, _) => DecoratedBox(
            decoration: const BoxDecoration(
              gradient: RadialGradient(
                colors: [_lightFelt, _felt],
                radius: 1.15,
              ),
            ),
            child: Column(
              children: [
                _buildHeader(),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _buildTrack(),
                        const SizedBox(height: 4),
                        _buildModes(),
                        _buildBetOptions(),
                        _buildWagerSettings(),
                        if (_notice != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Semantics(
                              liveRegion: true,
                              child: Text(
                                _notice!,
                                style: const TextStyle(
                                  color: _cream,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                if (_game.fundError case final message?) _buildError(message),
                _buildFooter(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader() {
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: _wood,
        border: Border(bottom: BorderSide(color: AppColors.gold)),
      ),
      child: Padding(
        padding: const EdgeInsets.only(left: 12, right: 4),
        child: Row(
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _american ? 'American Racetrack' : 'European Racetrack',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: _cream,
                        fontFamily: 'serif',
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    Text(
                      _american
                          ? 'Double zero · 38 pockets'
                          : 'Single zero · 37 pockets',
                      style: const TextStyle(color: _cream, fontSize: 11),
                    ),
                  ],
                ),
              ),
            ),
            if (_game.isTimerEnabled)
              ValueListenableBuilder<int>(
                valueListenable: widget.betTime,
                builder: (_, seconds, _) {
                  final urgent = seconds <= 5;
                  return Container(
                    key: const ValueKey('racetrack-countdown'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: urgent ? const Color(0xFF701F28) : _felt,
                      borderRadius: BorderRadius.circular(AppRadius.md),
                      border: Border.all(
                        color: urgent
                            ? const Color(0xFFFF9489)
                            : AppColors.gold,
                      ),
                    ),
                    child: Text.rich(
                      TextSpan(
                        style: const TextStyle(color: _cream, fontSize: 11),
                        children: [
                          TextSpan(
                            text: '${seconds}s',
                            style: const TextStyle(
                              fontSize: 19,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                          const TextSpan(text: ' to bet'),
                        ],
                      ),
                    ),
                  );
                },
              ),
            IconButton(
              tooltip: 'Close racetrack',
              color: _cream,
              onPressed: _close,
              icon: const Icon(Icons.close),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTrack() {
    final order = Racetrack.order(_game.wheelType);
    final topEnd = _american ? 19 : 18;
    final bottomStart = _american ? 20 : 21;
    final highlighted = _game.deleteMode
        ? const <int>{}
        : _mode == _BetMode.custom
        ? _custom
        : _preview.toSet();
    final top = order.sublist(1, topEnd);
    final bottom = order.sublist(bottomStart).reversed;

    return LayoutBuilder(
      builder: (_, constraints) {
        const capWidth = 48.0;
        final minWidth = top.length * 44.0 + 2 * capWidth + 4;
        final scrollable = minWidth > constraints.maxWidth;
        final track = Container(
          width: math.max(minWidth, constraints.maxWidth),
          height: 160,
          padding: const EdgeInsets.only(bottom: _wagerChipSize / 2 + 2),
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: _felt,
            borderRadius: BorderRadius.circular(38),
            border: Border.all(color: AppColors.gold, width: 2),
          ),
          child: Material(
            type: MaterialType.transparency,
            child: Row(
              children: [
                SizedBox(
                  width: capWidth,
                  height: double.infinity,
                  child: _pocket(0, highlighted),
                ),
                Expanded(
                  child: Column(
                    children: [
                      SizedBox(
                        height: 44,
                        child: Row(
                          children: [
                            for (final number in top)
                              Expanded(child: _pocket(number, highlighted)),
                          ],
                        ),
                      ),
                      Expanded(
                        child: Ink(
                          color: _lightFelt,
                          child: Padding(
                            padding: const EdgeInsets.only(
                              top: _wagerChipSize / 2,
                            ),
                            child: Center(
                              child: Text(
                                _game.deleteMode
                                    ? 'Tap a wagered pocket to remove one chip'
                                    : highlighted.isEmpty
                                    ? 'Clockwise wheel order'
                                    : '${highlighted.length} selected pockets',
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  color: _cream,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      SizedBox(
                        height: 44,
                        child: Row(
                          children: [
                            for (final number in bottom)
                              Expanded(child: _pocket(number, highlighted)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                SizedBox(
                  width: capWidth,
                  child: Column(
                    children: [
                      for (final number in order.sublist(topEnd, bottomStart))
                        Expanded(child: _pocket(number, highlighted)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );

        if (!scrollable) return track;
        return Scrollbar(
          controller: _trackScroll,
          thumbVisibility: true,
          child: SingleChildScrollView(
            controller: _trackScroll,
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.only(bottom: 7),
            child: track,
          ),
        );
      },
    );
  }

  Widget _pocket(int number, Set<int> highlighted) {
    final label = RNG.getDisplayNumber(number);
    final betId = Racetrack.straightBetId(number);
    final bet = _game.bets[betId];
    final color = RNG.getNumberColor(number);
    final active = highlighted.contains(number);
    final removable = _game.deleteMode && bet != null;
    final chipCount = bet?.chips.length ?? 0;
    return Semantics(
      key: ValueKey('racetrack-pocket-$number'),
      label: bet == null
          ? 'Pocket $label'
          : 'Pocket $label, ${_money(bet.amount)} wager, '
                '$chipCount ${chipCount == 1 ? 'chip' : 'chips'}'
                '${removable ? ', remove one chip' : ''}',
      selected: active,
      button: true,
      enabled: !_game.deleteMode || removable,
      child: Ink(
        decoration: BoxDecoration(
          color: tablePocketBackground(color, _game.tableAppearance),
          border: Border.all(
            color: removable
                ? const Color(0xFFFF948B)
                : active
                ? _cream
                : const Color(0xFF426E61),
            width: active || removable ? 1.5 : 0.4,
          ),
        ),
        child: InkWell(
          onTap: !_game.deleteMode || removable
              ? () => _tapPocket(number)
              : null,
          onLongPress: bet != null && _mode != _BetMode.custom
              ? () => _editBoard(() => _game.popLastChip(betId))
              : null,
          child: Stack(
            fit: StackFit.expand,
            clipBehavior: Clip.none,
            children: [
              Padding(
                padding: const EdgeInsets.only(
                  top: 2,
                  bottom: _wagerChipSize / 2 + 2,
                ),
                child: Center(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      label,
                      style: TextStyle(
                        color: tablePocketText(color, _game.tableAppearance),
                        fontFamily: _game.tableAppearance == 'classic'
                            ? 'serif'
                            : null,
                        fontSize: 18,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                ),
              ),
              if (bet != null)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: -_wagerChipSize / 2,
                  child: IgnorePointer(
                    child: ExcludeSemantics(
                      child: Center(child: _wagerChip(bet.amount)),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _wagerChip(double amount) {
    final color = switch (amount) {
      5 => AppColors.chipRed,
      25 => const Color(0xFF16733E),
      100 => AppColors.chipBlack,
      _ => AppColors.chipWhite,
    };
    return Container(
      width: _wagerChipSize,
      height: _wagerChipSize,
      padding: const EdgeInsets.symmetric(horizontal: 2),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white60),
        boxShadow: const [
          BoxShadow(color: Colors.black54, blurRadius: 3, offset: Offset(0, 2)),
        ],
      ),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          _money(amount),
          style: TextStyle(
            color: color == AppColors.chipWhite
                ? AppColors.chipBlack
                : Colors.white,
            fontSize: 11,
            fontWeight: FontWeight.w800,
          ),
        ),
      ),
    );
  }

  Widget _buildModes() {
    final modes = {
      _BetMode.presets: _american ? '10 to Win' : 'Sectors',
      _BetMode.straight: 'Straight Up',
      _BetMode.neighbors: 'Neighbors',
      _BetMode.half: 'Half Wheel ($_halfSize)',
      _BetMode.custom: 'Custom',
    };
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final mode in modes.entries)
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: ChoiceChip(
                label: Text(mode.value),
                selected: _mode == mode.key,
                onSelected: (_) => _selectMode(mode.key),
                showCheckmark: false,
                backgroundColor: _felt,
                selectedColor: _lightFelt,
                labelStyle: const TextStyle(
                  color: _cream,
                  fontWeight: FontWeight.w700,
                ),
                side: BorderSide(
                  color: _mode == mode.key
                      ? AppColors.gold
                      : const Color(0xFF426E61),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildBetOptions() {
    final captions = switch (_mode) {
      _BetMode.straight => 'Tap a pocket to place a straight-up bet.',
      _BetMode.neighbors =>
        'Tap a pocket to bet on it and its ${2 * _neighbors} neighbors.',
      _BetMode.half =>
        'Tap the first of $_halfSize consecutive pockets clockwise.',
      _BetMode.custom =>
        'Build your own group of pockets anywhere on the wheel. Tap to add or '
            'remove pockets, then place the same straight-up wager on each '
            'selected pocket in one go.',
      _BetMode.presets => _preview.map(RNG.getDisplayNumber).join(', '),
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_mode == _BetMode.presets)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final preset in Racetrack.presets(_game.wheelType))
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: _action(
                      '${preset.name}\n${_money(preset.chipCount * _unitPrice)} · ${preset.pockets.length} pockets',
                      _game.deleteMode
                          ? null
                          : () => _place(
                              preset.legs,
                              preset.pockets,
                              preset.name,
                            ),
                    ),
                  ),
              ],
            ),
          ),
        if (_mode == _BetMode.neighbors)
          _buildStepper(
            'Neighbors per side',
            _neighbors,
            5,
            (count) => setState(() {
              _neighbors = count;
              _preview = [];
            }),
          ),
        if (captions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Text(
              captions,
              style: const TextStyle(color: _cream, fontSize: 12),
            ),
          ),
        if (_mode == _BetMode.custom && _custom.isNotEmpty)
          Text(
            _custom.map(RNG.getDisplayNumber).join(', '),
            style: const TextStyle(color: _cream, fontSize: 12),
          ),
        if (_mode == _BetMode.custom)
          Wrap(
            spacing: 6,
            children: [
              _action(
                'Reset selection',
                _custom.isEmpty ? null : () => setState(_custom.clear),
              ),
              _action(
                'Place ${_money(_custom.length * _unitPrice)} wager',
                _custom.isEmpty || _game.deleteMode
                    ? null
                    : () {
                        final pockets = _custom.toList();
                        _place(
                          Racetrack.straightUp(pockets),
                          pockets,
                          'Custom wager',
                        );
                      },
              ),
            ],
          ),
      ],
    );
  }

  Widget _buildWagerSettings() {
    final sharedWagers = _game.deleteMode
        ? _game.bets.values.where(
            (bet) => Bets.betMap[bet.betId]?.type != BetType.straight,
          )
        : const <PlacedBet>[];
    const textStyle = TextStyle(
      color: _cream,
      fontSize: 12,
      fontWeight: FontWeight.w700,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 12,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _buildStepper('Chips per bet', _units, 10, (value) {
              setState(() => _units = value);
              widget.onChipsPerBetChanged?.call(value);
            }),
            Text('${_money(_unitPrice)} per straight-up bet', style: textStyle),
            Text('Balance ${_money(_game.balance)}', style: textStyle),
            Text('Total bet ${_money(_game.totalBet)}', style: textStyle),
          ],
        ),
        if (sharedWagers.isNotEmpty)
          ExpansionTile(
            title: const Text('Shared board wagers', style: textStyle),
            tilePadding: EdgeInsets.zero,
            children: [
              for (final bet in sharedWagers)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    Bets.betMap[bet.betId]?.label ?? bet.betId,
                    style: textStyle,
                  ),
                  subtitle: Text(_money(bet.amount), style: textStyle),
                  trailing: IconButton(
                    tooltip:
                        'Remove one chip from ${Bets.betMap[bet.betId]?.label ?? bet.betId}',
                    color: _cream,
                    icon: const Icon(Icons.close),
                    onPressed: () =>
                        _editBoard(() => _game.popLastChip(bet.betId)),
                  ),
                ),
            ],
          ),
      ],
    );
  }

  Widget _buildError(String message) {
    return Semantics(
      liveRegion: true,
      child: ColoredBox(
        color: const Color(0xFF701F28),
        child: Row(
          children: [
            const SizedBox(width: 12),
            const Icon(Icons.error_outline, color: _cream, size: 18),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                message,
                style: const TextStyle(
                  color: _cream,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            IconButton(
              tooltip: 'Dismiss betting message',
              onPressed: () => _game.setFundError(null),
              color: _cream,
              icon: const Icon(Icons.close, size: 18),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFooter() {
    final canBet = _game.phase == GamePhase.betting;
    final canEdit = canBet && _game.bets.isNotEmpty;
    final tray = ChipTray(
      selectedChip: _game.selectedChip,
      onSelectChip: _game.setSelectedChip,
      balance: _game.balance,
      totalBet: _game.totalBet,
      disabled: !canBet,
      padding: const EdgeInsets.fromLTRB(2, 4, 8, 4),
    );
    final actions = Wrap(
      spacing: 4,
      runSpacing: 2,
      children: [
        Tooltip(
          message: 'Toggle remove bets mode',
          child: Semantics(
            toggled: _game.deleteMode,
            child: _action(
              _game.deleteMode ? 'X OFF' : 'X',
              canEdit ? () => _editBoard(_game.toggleDeleteMode) : null,
              danger: _game.deleteMode,
            ),
          ),
        ),
        Tooltip(
          message: 'Add \$1 to each inside chip',
          child: _action(
            '+1',
            _game.canIncrementAllChips
                ? () => _editBoard(() => _game.adjustAllChips(1))
                : null,
          ),
        ),
        Tooltip(
          message: 'Subtract \$1 from each inside chip',
          child: _action(
            '−1',
            canBet && _game.hasInsideChips
                ? () => _editBoard(() => _game.adjustAllChips(-1))
                : null,
          ),
        ),
        _action('Clear', canEdit ? () => _editBoard(_game.clearBets) : null),
        _action('Undo', canEdit ? () => _editBoard(_game.clearLastBet) : null),
        _action(
          'Rebet',
          canBet && _game.hasLastSpin ? () => _editBoard(_game.rebet) : null,
        ),
        _action('2×', canEdit ? () => _editBoard(_game.doubleAllBets) : null),
        _action('Spin', canBet ? _spin : null, primary: true),
      ],
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      decoration: const BoxDecoration(
        gradient: _wood,
        border: Border(top: BorderSide(color: AppColors.gold)),
      ),
      child: LayoutBuilder(
        builder: (_, constraints) {
          if (constraints.maxWidth >= 770 &&
              MediaQuery.textScalerOf(context).scale(12) <= 14) {
            return Row(
              children: [
                Expanded(child: tray),
                actions,
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [tray, actions],
          );
        },
      ),
    );
  }

  Widget _buildStepper(
    String label,
    int value,
    int maximum,
    ValueChanged<int> onChanged,
  ) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(label, style: const TextStyle(color: _cream, fontSize: 11)),
        IconButton(
          tooltip: 'Decrease ${label.toLowerCase()}',
          color: _cream,
          onPressed: value > 1 ? () => onChanged(value - 1) : null,
          icon: const Icon(Icons.remove, size: 17),
        ),
        Text(
          '$value',
          style: const TextStyle(color: _cream, fontWeight: FontWeight.w800),
        ),
        IconButton(
          tooltip: 'Increase ${label.toLowerCase()}',
          color: _cream,
          onPressed: value < maximum ? () => onChanged(value + 1) : null,
          icon: const Icon(Icons.add, size: 17),
        ),
      ],
    );
  }

  Widget _action(
    String text,
    VoidCallback? onPressed, {
    bool primary = false,
    bool danger = false,
  }) {
    return OutlinedButton(
      onPressed: onPressed,
      style: OutlinedButton.styleFrom(
        foregroundColor: _cream,
        backgroundColor: danger
            ? const Color(0xFF701F28)
            : primary
            ? AppColors.feltGreen
            : _felt,
        minimumSize: const Size(44, 38),
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        side: BorderSide(
          color: onPressed == null
              ? AppColors.gold.withValues(alpha: .25)
              : AppColors.gold,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
      ),
      child: Text(text, textAlign: TextAlign.center),
    );
  }

  String _money(double amount) {
    final parts = amount
        .toStringAsFixed(amount == amount.roundToDouble() ? 0 : 2)
        .split('.');
    parts[0] = parts[0].replaceAllMapped(
      RegExp(r'\B(?=(\d{3})+(?!\d))'),
      (_) => ',',
    );
    return '\$${parts.join('.')}';
  }
}
