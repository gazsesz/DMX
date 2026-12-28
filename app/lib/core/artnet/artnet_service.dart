import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../../models/artnet_settings.dart';
import '../../models/universe_config.dart';
import '../playback/dimmer_dropout.dart';
import 'artnet_packet.dart';
import 'sacn_packet.dart';

/// A momentary effect layered over a universe's frame on its way out — see
/// `momentary_fx.dart`. Returning the frame it was handed means "unchanged".
typedef OutputOverride = Uint8List Function(UniverseConfig universe, Uint8List frame);

class ArtPollResult {
  final bool success;
  final Duration latency;
  final String? replyFrom;

  const ArtPollResult({
    required this.success,
    required this.latency,
    this.replyFrom,
  });
}

/// Owns the UDP socket and per-universe DMX buffers, and talks Art-Net to
/// whatever node is configured in [ArtNetSettings] (e.g. an EasyNode Blue),
/// and/or sACN to each universe's multicast group — see [ArtNetSettings.protocol].
class ArtNetService {
  RawDatagramSocket? _socket;
  ArtNetSettings _settings = const ArtNetSettings();

  final Map<String, Uint8List> _buffers = {};
  final Map<String, int> _sequences = {};
  final Map<String, UniverseConfig> _knownUniverses = {};

  Timer? _keepAliveTimer;
  bool _demoMode = false;

  /// The shortest gap between two frames of one universe. The Live Grid
  /// renders at 40 fps; sending all of that (plus the keep-alive) swamped
  /// a Wi-Fi node that takes less, and the surplus queued up on the tablet
  /// until the rig ran seconds, then minutes, behind — Stop and Blackout
  /// included. Faster changes are merged: the newest state goes out at the
  /// next slot.
  static const minFrameGap = Duration(milliseconds: 40);

  final Stopwatch _clock = Stopwatch()..start();
  final Map<String, int> _lastSentUs = {};
  final Map<String, Uint8List> _lastSentData = {};
  final Map<String, Timer> _pendingSend = {};

  /// This sender's E1.31 component identifier. Receivers merge and
  /// prioritise by CID, so it has to be stable for as long as the app runs
  /// — one per service instance, generated once.
  final Uint8List _cid = _randomCid();

  /// What a console shows in its list of sACN sources.
  static const _sourceName = 'SmART DMX Controller';

  double _master = 1.0;
  Map<String, Set<int>> _masterChannels = const {};

  /// Grand master, 0..1 — scales intensity on the way out *only*.
  ///
  /// Deliberately applied at send time rather than to the buffers: the
  /// buffers keep the levels the show actually programmed, so pulling the
  /// master down and back up restores exactly what was there. Writing the
  /// scaled values into the buffers instead would quietly destroy the
  /// original levels the first time anyone touched it.
  double get master => _master;

  set master(double value) {
    final clamped = value.clamp(0.0, 1.0);
    if (clamped == _master) return;
    _master = clamped;
    _refreshAll();
  }

  OutputOverride? _override;

  /// The live colour layer — see `color_override.dart`. Applied first, so the
  /// momentary effects (a blinder, a freeze) and the dropout still act on the
  /// recoloured look. Held outside the buffers like [outputOverride], so
  /// clearing it puts the scenes' own colours straight back.
  OutputOverride? get colorOverride => _colorOverride;
  OutputOverride? _colorOverride;

  set colorOverride(OutputOverride? override) {
    _colorOverride = override;
    _refreshAll();
  }

  /// The momentary layer — strobe, blinder, freeze — applied to every frame
  /// on its way out.
  ///
  /// Held *outside* the buffers for the same reason [master] is: the buffers
  /// keep the levels the show programmed, so letting go of a momentary button
  /// puts the previous look straight back instead of having to rebuild it.
  /// It sits under the master, so pulling the master down still takes a
  /// blinded or frozen stage with it.
  ///
  /// Setting it re-sends every universe: an effect has to reach the rig the
  /// moment the finger lands, not on the next keep-alive.
  OutputOverride? get outputOverride => _override;

  set outputOverride(OutputOverride? override) {
    _override = override;
    _refreshAll();
  }

  /// Channels to take dark in a universe right now — the dimmer dropout. Null
  /// or empty means none. Applied after [outputOverride] and under [master],
  /// and held outside the buffers like both, so the dark ends on whatever the
  /// layers have been playing underneath.
  Set<int> Function(UniverseConfig universe)? darkChannels;

  /// Channels part-way through a dropout's fade-out, with their gain (0..1).
  /// Applied together with [darkChannels].
  Map<int, double> Function(UniverseConfig universe)? dimChannels;

  /// Sends at ~30 Hz instead of once a second while something is chopping the
  /// output. A dropout's frame that gets lost on Wi-Fi would otherwise leave
  /// the lamp dark until the next keep-alive, a second later.
  bool get fastRefresh => _fastRefresh;
  bool _fastRefresh = false;

  set fastRefresh(bool value) {
    if (value == _fastRefresh) return;
    _fastRefresh = value;
    if (_keepAliveTimer != null) _startKeepAlive();
  }

  void _startKeepAlive() {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = Timer.periodic(
      _fastRefresh ? const Duration(milliseconds: 33) : const Duration(seconds: 1),
      (_) => _refreshAll(),
    );
  }

  /// The channels of [within] that one of [layers] currently owns in
  /// [universe] — what a dropout aimed at those layers is allowed to cut.
  Set<int> channelsOwnedBy(UniverseConfig universe, Set<String> layers, Set<int> within) {
    final owners = _owners[universe.id];
    if (owners == null) return const {};
    return {
      for (final channel in within)
        if (channel >= 0 && channel < owners.length && layers.contains(owners[channel])) channel,
    };
  }

  /// Re-sends every known universe. What a momentary effect calls when its
  /// own layer changed — a strobe's phase flipping — and the show itself
  /// has written nothing to flush.
  void refreshOutput() => _refreshAll();

  /// A copy of [universe]'s current buffer, for an effect that has to hold on
  /// to the look it started from.
  Uint8List snapshotFrame(UniverseConfig universe) => Uint8List.fromList(_bufferFor(universe));

  /// Which channels [master] scales, per universe — see `masterChannelsFor`.
  /// Everything not listed goes out untouched, so pan/tilt, gobo and strobe
  /// are never dimmed.
  void setMasterChannels(Map<String, Set<int>> byUniverse) {
    _masterChannels = byUniverse;
    if (_master < 1.0) _refreshAll();
  }

  /// The buffer as it should leave the device. Returns the buffer itself at
  /// full master, so the normal case allocates nothing.
  Uint8List _withMaster(UniverseConfig universe, Uint8List buffer) {
    if (_master >= 1.0) return buffer;
    final channels = _masterChannels[universe.id];
    if (channels == null || channels.isEmpty) return buffer;
    final scaled = Uint8List.fromList(buffer);
    for (final channel in channels) {
      if (channel < 0 || channel > 511) continue;
      scaled[channel] = (buffer[channel] * _master).round().clamp(0, 255);
    }
    return scaled;
  }

  static Uint8List _randomCid() {
    final random = Random.secure();
    return Uint8List.fromList([for (var i = 0; i < 16; i++) random.nextInt(256)]);
  }

  /// Demo mode counts as connected on purpose: every screen gates triggers
  /// on this, and the whole point is to let a show be written with no node
  /// on the network. Nothing is transmitted — [_send] has no socket to use —
  /// but the channel buffers still update, which is what the 2D stage view
  /// draws from.
  bool get isConnected => _socket != null || _demoMode;
  bool get isDemoMode => _demoMode;
  ArtNetSettings get settings => _settings;

  /// Opens the sending socket. Call once, e.g. from the Settings screen.
  Future<void> connect(ArtNetSettings settings) async {
    await disconnect();
    _settings = settings;
    _demoMode = settings.demoMode;
    if (_demoMode) return;
    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    socket.broadcastEnabled = settings.broadcast;
    _socket = socket;

    // Re-send the last known state of every universe periodically so a
    // dropped UDP packet (or a node that just powered on) doesn't leave
    // fixtures stuck on a stale value.
    _startKeepAlive();
  }

  Future<void> disconnect() async {
    _keepAliveTimer?.cancel();
    _keepAliveTimer = null;
    // A frame still waiting for its slot (a last Blackout) goes out first.
    for (final entry in _pendingSend.entries.toList()) {
      entry.value.cancel();
      final universe = _knownUniverses[entry.key];
      if (universe != null) _sendNow(universe, keepAlive: true);
    }
    _pendingSend.clear();
    _lastSentData.clear();
    _lastSentUs.clear();
    _socket?.close();
    _socket = null;
    _demoMode = false;
  }

  void updateSettings(ArtNetSettings settings) {
    _settings = settings;
    _socket?.broadcastEnabled = settings.broadcast;
  }

  /// Sets one channel in [universe]'s buffer. Pass `send: false` when
  /// setting several channels in a row (e.g. a whole fixture or scene) and
  /// call [flush] once afterwards — sending one packet per changed channel
  /// floods the node with redundant traffic and can overwhelm it.
  void setChannel(UniverseConfig universe, int channel, int value, {bool send = true}) {
    final buffer = _bufferFor(universe);
    if (channel < 0 || channel > 511) return;
    buffer[channel] = value.clamp(0, 255);
    if (send) _send(universe);
  }

  // --- Layer arbitration -------------------------------------------------
  //
  // Several layers can drive the same channel. The one started most
  // recently wins it (LTP, the way a console's playbacks behave), and when
  // it lets go the channel falls back to the next most recent layer still
  // asking for it — so a flash fired over a running chase takes the lamps
  // it names, and hands them back the moment it stops.

  int _claimCounter = 0;
  final Map<String, int> _layerStamps = {};

  /// Universe id → per-channel owning layer.
  final Map<String, List<String?>> _owners = {};

  /// Layer → universe id → channel → the value that layer last asked for,
  /// whether or not it currently owns the channel.
  final Map<String, Map<String, Map<int, int>>> _layerValues = {};

  /// Layer → universe id → the only channels that layer may write. A layer
  /// with no entry writes anywhere. See [setLayerScope].
  final Map<String, Map<String, Set<int>>> _layerScopes = {};

  /// Limits [layer] to [allowed] (universe id → channels): its writes to any
  /// other channel are dropped, and what it already holds outside the scope
  /// is handed back (to the next layer asking for it, or left as it was).
  /// Pass null to lift the limit. Used to confine a song show to some fixtures.
  void setLayerScope(String layer, Map<String, Set<int>>? allowed) {
    if (allowed == null) {
      _layerScopes.remove(layer);
      return;
    }
    _layerScopes[layer] = allowed;
    releaseLayer(layer, keep: allowed);
  }

  /// Whether [layer] is currently limited to some channels.
  bool layerIsScoped(String layer) => _layerScopes.containsKey(layer);

  /// Marks [layer] as the newest thing started: from now on it wins every
  /// channel it shares with a layer started before it.
  void claimLayer(String layer) => _layerStamps[layer] = ++_claimCounter;

  int _stampOf(String layer) => _layerStamps[layer] ?? 0;

  List<String?> _ownersFor(UniverseConfig universe) =>
      _owners.putIfAbsent(universe.id, () => List<String?>.filled(512, null));

  /// Whether [layer] is currently asking for [channel] — what a layer that
  /// has to black the rig out around another one checks before touching it.
  bool layerHolds(String layer, UniverseConfig universe, int channel) =>
      _layerValues[layer]?[universe.id]?.containsKey(channel) ?? false;

  /// [setChannel] on behalf of [layer]: remembered for that layer, and
  /// written out only if no layer started after it holds the channel. Call
  /// [flush] afterwards, as with `setChannel(send: false)`.
  void setLayerChannel(UniverseConfig universe, int channel, int value, String layer) {
    if (channel < 0 || channel > 511) return;
    final scope = _layerScopes[layer];
    if (scope != null && !(scope[universe.id]?.contains(channel) ?? false)) return;
    final clamped = value.clamp(0, 255);
    _layerValues.putIfAbsent(layer, () => {}).putIfAbsent(universe.id, () => {})[channel] = clamped;
    final owners = _ownersFor(universe);
    final owner = owners[channel];
    if (owner != null && owner != layer && _stampOf(owner) > _stampOf(layer)) return;
    owners[channel] = layer;
    _bufferFor(universe)[channel] = clamped;
  }

  /// Lets go of every channel [layer] holds, except those in [keep]
  /// (universe id → channels). Each released channel goes to the newest
  /// other layer still asking for it; with none, it keeps its level — a
  /// stopped layer leaves its look on stage rather than blacking out.
  void releaseLayer(String layer, {Map<String, Set<int>> keep = const {}}) {
    final values = _layerValues[layer];
    if (values == null) return;
    for (final entry in values.entries.toList()) {
      final universeId = entry.key;
      final kept = keep[universeId] ?? const <int>{};
      final owners = _owners[universeId];
      final buffer = _buffers[universeId];
      var touched = false;
      for (final channel in entry.value.keys.toList()) {
        if (kept.contains(channel)) continue;
        entry.value.remove(channel);
        if (owners == null || owners[channel] != layer) continue;
        owners[channel] = null;
        String? next;
        var nextStamp = -1;
        for (final other in _layerValues.entries) {
          if (other.key == layer || other.value[universeId]?[channel] == null) continue;
          final stamp = _stampOf(other.key);
          if (stamp > nextStamp) {
            next = other.key;
            nextStamp = stamp;
          }
        }
        if (next != null && buffer != null) {
          owners[channel] = next;
          buffer[channel] = _layerValues[next]![universeId]![channel]!;
          touched = true;
        }
      }
      if (entry.value.isEmpty) values.remove(universeId);
      final universe = _knownUniverses[universeId];
      if (touched && universe != null) _send(universe);
    }
    if (values.isEmpty) _layerValues.remove(layer);
  }

  void setUniverseData(UniverseConfig universe, Uint8List data, {bool send = true}) {
    final buffer = _bufferFor(universe);
    buffer.setRange(0, data.length.clamp(0, 512), data);
    if (send) _send(universe);
  }

  /// Sends the current buffer for [universe] on every enabled protocol. Call
  /// this once after a batch of [setChannel](send: false) calls.
  void flush(UniverseConfig universe) => _send(universe);

  void blackoutUniverse(UniverseConfig universe) {
    _bufferFor(universe).fillRange(0, 512, 0);
    _send(universe);
  }

  void blackoutAll(Iterable<UniverseConfig> universes) {
    for (final universe in universes) {
      blackoutUniverse(universe);
    }
  }

  /// Sends an ArtPoll and waits briefly for any ArtPollReply, to verify a
  /// node is actually reachable at the configured host/port.
  Future<ArtPollResult> testConnection({
    Duration timeout = const Duration(seconds: 2),
  }) async {
    final probe = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    probe.broadcastEnabled = true;
    final stopwatch = Stopwatch()..start();
    final completer = Completer<ArtPollResult>();

    final subscription = probe.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = probe.receive();
      if (datagram == null) return;
      if (isArtPollReply(datagram.data) && !completer.isCompleted) {
        stopwatch.stop();
        completer.complete(
          ArtPollResult(
            success: true,
            latency: stopwatch.elapsed,
            replyFrom: datagram.address.address,
          ),
        );
      }
    });

    try {
      probe.send(buildArtPollPacket(), InternetAddress(_settings.host), _settings.port);
      return await completer.future.timeout(
        timeout,
        onTimeout: () => ArtPollResult(success: false, latency: stopwatch.elapsed),
      );
    } catch (_) {
      return ArtPollResult(success: false, latency: stopwatch.elapsed);
    } finally {
      await subscription.cancel();
      probe.close();
    }
  }

  /// The last value sent (or buffered) for one channel — used to compute
  /// fade start points without keeping a second copy of the state.
  int getChannelValue(UniverseConfig universe, int channel) {
    if (channel < 0 || channel > 511) return 0;
    return _buffers[universe.id]?[channel] ?? 0;
  }

  Uint8List _bufferFor(UniverseConfig universe) {
    _knownUniverses[universe.id] = universe;
    return _buffers.putIfAbsent(universe.id, () => Uint8List(512));
  }

  void _refreshAll() {
    for (final universe in _knownUniverses.values) {
      _send(universe, keepAlive: true);
    }
  }

  /// A send throws when the network drops (a Wi-Fi blip: "Network is
  /// unreachable"). That used to escape into the playback loop and end it
  /// mid-show; a lost frame is harmless, the next tick sends the state again.
  ///
  /// At most one frame per [minFrameGap] per universe; a frame identical to
  /// the last one sent is skipped, except as the [keepAlive] refresh.
  void _send(UniverseConfig universe, {bool keepAlive = false}) {
    if (_socket == null) return;
    final id = universe.id;
    if (_pendingSend.containsKey(id)) return; // the queued slot sends the newest state
    final last = _lastSentUs[id];
    final gapUs = minFrameGap.inMicroseconds;
    final since = last == null ? gapUs : _clock.elapsedMicroseconds - last;
    if (since < gapUs) {
      _pendingSend[id] = Timer(Duration(microseconds: gapUs - since), () {
        _pendingSend.remove(id);
        _sendNow(universe, keepAlive: keepAlive);
      });
      return;
    }
    _sendNow(universe, keepAlive: keepAlive);
  }

  void _sendNow(UniverseConfig universe, {required bool keepAlive}) {
    try {
      _sendFrame(universe, keepAlive: keepAlive);
    } on SocketException {
      // dropped frame
    } on OSError {
      // dropped frame
    }
  }

  void _sendFrame(UniverseConfig universe, {bool keepAlive = false}) {
    final socket = _socket;
    if (socket == null) return;
    final buffer = _buffers[universe.id];
    if (buffer == null) return;
    final coloured = _colorOverride?.call(universe, buffer) ?? buffer;
    final overridden = _override?.call(universe, coloured) ?? coloured;
    final dark = darkChannels?.call(universe) ?? const <int>{};
    final dim = dimChannels?.call(universe);
    final data = _withMaster(universe, applyDropout(overridden, dark, dim));
    final previous = _lastSentData[universe.id];
    if (!keepAlive && previous != null && _sameFrame(previous, data)) return;
    _lastSentData[universe.id] = Uint8List.fromList(data);
    _lastSentUs[universe.id] = _clock.elapsedMicroseconds;
    final nextSequence = ((_sequences[universe.id] ?? 0) % 255) + 1;
    _sequences[universe.id] = nextSequence;
    final protocol = _settings.protocol;

    if (protocol.sendsArtNet) {
      socket.send(
        buildArtDmxPacket(
          net: universe.net,
          subNet: universe.subNet,
          universe: universe.universe,
          sequence: nextSequence,
          dmxData: data,
        ),
        InternetAddress(_settings.host),
        _settings.port,
      );
    }

    if (protocol.sendsSacn) {
      // sACN addresses the universe, not the node: the packet goes to the
      // universe's own multicast group and whichever nodes subscribed to it
      // pick it up. Nothing here depends on the configured host.
      socket.send(
        buildSacnDataPacket(
          universe: universe.sacnUniverse,
          sequence: nextSequence,
          dmxData: data,
          cid: _cid,
          sourceName: _sourceName,
          priority: _settings.sacnPriority,
        ),
        InternetAddress(sacnMulticastAddress(universe.sacnUniverse)),
        sacnPort,
      );
    }
  }

  static bool _sameFrame(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
