import 'bets.dart';
import 'rng.dart';

class RacetrackPreset {
  RacetrackPreset(this.name, Iterable<BetChipCount> legs)
    : legs = List.unmodifiable(legs);

  final String name;
  final List<BetChipCount> legs;

  late final int chipCount = legs.fold(0, (total, leg) => total + leg.chips);
  late final List<int> pockets = List.unmodifiable(
    {for (final leg in legs) ...Bets.betMap[leg.betId]!.numbers}.toList()
      ..sort((a, b) => _displayOrder(a).compareTo(_displayOrder(b))),
  );

  static int _displayOrder(int pocket) => pocket == 37 ? 1 : pocket * 2;
}

class Racetrack {
  static final _american = List<RacetrackPreset>.unmodifiable([
    RacetrackPreset(
      'Green Neighbors',
      straightUp([0, 37, 1, 2, 9, 10, 13, 14, 27, 28]),
    ),
    RacetrackPreset(
      'Middles',
      straightUp([5, 6, 7, 8, 17, 18, 19, 20, 31, 32]),
    ),
    RacetrackPreset(
      'High Orphans',
      straightUp([22, 23, 24, 25, 26, 29, 30, 33, 34, 35, 36]),
    ),
    RacetrackPreset(
      'Low Orphans',
      straightUp([3, 4, 11, 12, 15, 16, 21, 22, 23, 24]),
    ),
  ]);

  static final _european = List<RacetrackPreset>.unmodifiable([
    RacetrackPreset('Voisins du Zéro', [
      (betId: 'trio-0-2-3', chips: 2),
      ..._splits(['4-7', '12-15', '18-21', '19-22', '32-35']),
      (betId: 'corner-25-26-28-29', chips: 2),
    ]),
    RacetrackPreset(
      'Tiers du Cylindre',
      _splits(['5-8', '10-11', '13-16', '23-24', '27-30', '33-36']),
    ),
    RacetrackPreset('Orphelins', [
      ...straightUp([1]),
      ..._splits(['6-9', '14-17', '17-20', '31-34']),
    ]),
    RacetrackPreset('Jeu Zéro', [
      ..._splits(['0-3', '12-15', '32-35']),
      ...straightUp([26]),
    ]),
  ]);

  static List<RacetrackPreset> presets(WheelType wheel) =>
      wheel == WheelType.american ? _american : _european;

  static List<int> order(WheelType wheel) => wheel == WheelType.american
      ? RNG.americanWheelOrder
      : RNG.europeanWheelOrder;

  static String straightBetId(int pocket) =>
      'straight-${RNG.getDisplayNumber(pocket)}';

  static List<BetChipCount> straightUp(Iterable<int> pockets) => [
    for (final pocket in pockets) (betId: straightBetId(pocket), chips: 1),
  ];

  static Iterable<BetChipCount> _splits(List<String> pairs) =>
      pairs.map((pair) => (betId: 'split-$pair', chips: 1));

  static List<int> arc(
    WheelType wheel,
    int pocket, {
    required int count,
    int before = 0,
  }) {
    final pockets = order(wheel);
    final index = pockets.indexOf(pocket);
    if (index < 0 || count <= 0) return [];
    final start = (index - before) % pockets.length;
    return List.generate(
      count.clamp(0, pockets.length),
      (offset) => pockets[(start + offset) % pockets.length],
    );
  }
}
