/// Block RAM cells that hold the slices of one read word. When the read of
/// one cell collides with a write on the same edge and gives X, the reads of
/// the other cells on that edge give X too, so the whole word reads X. It
/// acts in simulation only and does not change the emitted SystemVerilog.
class HarborRamSimGroup {
  final _members = <void Function(int port, int time)>[];
  int _time = -1;
  int _port = -1;

  /// Adds a cell. [onCollide] makes the read of its port [port] at [time] X
  /// when that read already occurred.
  void add(void Function(int port, int time) onCollide) =>
      _members.add(onCollide);

  /// True when a cell of the group found a collision on [port] at [time].
  bool collided(int port, int time) => _time == time && _port == port;

  /// Makes the read of [port] at [time] X in every cell of the group.
  void collide(int port, int time) {
    if (collided(port, time)) return;
    _time = time;
    _port = port;
    for (final m in _members) {
      m(port, time);
    }
  }
}
