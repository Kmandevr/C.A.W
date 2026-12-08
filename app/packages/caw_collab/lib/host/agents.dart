// AI agents as session members (owner, 2026-12-08): an agent belongs to a human member (its owner), joins through
// its owner's connection under an id derived from the owner's, is vouched for by an attestation the owner's device
// key signs, and acts with grants that never exceed its owner's (and that the host may cap further).
import 'dart:convert';
import 'dart:typed_data';

import 'package:caw_services/sha256.dart';

import '../ids.dart';
import '../net/device_key.dart';
import '../ops.dart';
import '../presence.dart' show cleanAvatarName, maxAvatarName;
import '../tree.dart';
import 'permissions.dart';

final _agentId = RegExp(r'^ag[0-9a-f]{30}$');
final _localId = RegExp(r'^[0-9A-Za-z]{1,32}$');

/// The session id of the agent [localId] of member [owner]: `ag` and 30 hex digits of a hash of both, so it is the
/// same in every session, can't be a device member id (32 hex digits) and two owners' agents never share one.
String agentIdOf(String owner, String localId) => 'ag${sha256Hex(utf8.encode('caw-agent|$owner|$localId')).substring(0, 30)}';

/// Whether [id] has the form of an agent's id ([agentIdOf]).
bool isAgentId(String id) => _agentId.hasMatch(id);

/// Whether [id] is a usable local agent id (the connector's identity id): 1 to 32 base-62 characters.
bool isValidAgentLocalId(String id) => _localId.hasMatch(id);

/// The most agents one member may bring, and the most a session holds.
const int maxAgentsPerOwner = 4, maxAgentsPerSession = 64;

/// The most agent ids one member may ever register in a session (each local id is another): the host remembers
/// every agent id that joined, with the session, so this keeps that record bounded.
const int maxAgentIdsPerOwner = 16;

/// What the owner's device key signs to vouch for an agent: the session, the owner, the agent's local id and name,
/// and the grants the owner gives it (null: as many as the owner has). Every member can check it, so the host
/// can't make up an agent for someone.
class AgentAttestation {
  const AgentAttestation({
    required this.sessionId,
    required this.owner,
    required this.localId,
    required this.name,
    this.grants,
    required this.publicKey,
    required this.signature,
  });

  final String sessionId, owner, localId, name;
  final List<Grant>? grants;

  /// The owner's 32-byte Ed25519 public key ([memberIdOf] it is [owner]) and its 64-byte signature.
  final Uint8List publicKey, signature;

  /// The agent's id in the session.
  String get agent => agentIdOf(owner, localId);

  /// The bytes signed: a fixed tag and each field on its own line (none can hold a newline), grants canonical.
  static List<int> signedBytes(String sessionId, String owner, String localId, String name, List<Grant>? grants) {
    final g = grants == null ? '*' : jsonEncode([for (final x in _sorted(grants)) '${x.capability.wire}@${x.scope}']);
    return utf8.encode('caw-agent-v1\n$sessionId\n$owner\n$localId\n${jsonEncode(name)}\n$g');
  }

  static List<Grant> _sorted(List<Grant> grants) => [...grants]
    ..sort((a, b) => '${a.capability.wire}@${a.scope}'.compareTo('${b.capability.wire}@${b.scope}'));

  /// Signs an attestation with the owner's [key]. [name] is cleaned as an avatar name is.
  static Future<AgentAttestation> sign(DeviceKey key,
      {required String sessionId, required String localId, required String name, List<Grant>? grants}) async {
    if (!isValidAgentLocalId(localId)) throw ArgumentError.value(localId, 'localId');
    final clean = cleanAvatarName(name);
    final sig = await key.sign(signedBytes(sessionId, key.memberId, localId, clean, grants));
    return AgentAttestation(
        sessionId: sessionId, owner: key.memberId, localId: localId, name: clean, grants: grants, publicKey: key.publicKey, signature: sig);
  }

  /// Why this attestation doesn't vouch for an agent of [member] in [session], or null when it does.
  Future<String?> problem({required String session, required String member}) async {
    if (sessionId != session) return 'The attestation is for another session.';
    if (owner != member) return 'An agent joins only through its owner\'s connection.';
    if (!isValidAgentLocalId(localId)) return 'The agent\'s id is malformed.';
    if (name.isEmpty || name != cleanAvatarName(name)) return 'The agent\'s name is empty or not clean.';
    if (publicKey.length != 32 || memberIdOf(publicKey) != owner) return 'The key is not the owner\'s device key.';
    if (!await DeviceKey.verify(publicKey, signedBytes(sessionId, owner, localId, name, grants), signature)) {
      return 'The owner\'s signature does not check.';
    }
    return null;
  }

  Map<String, Object?> toJson() => {
        'session': sessionId,
        'owner': owner,
        'local': localId,
        'name': name,
        if (grants != null) 'grants': [for (final g in grants!) g.toJson()],
        'key': base64Url.encode(publicKey),
        'sig': base64Url.encode(signature),
      };

  /// From untrusted JSON; throws [FormatException] when malformed (the signature is checked by [problem]).
  static AgentAttestation fromJson(Object? j, {int maxGrants = 64}) {
    if (j is! Map) throw const FormatException('an attestation is not an object');
    final s = j['session'], o = j['owner'], l = j['local'], n = j['name'], k = j['key'], sig = j['sig'], g = j['grants'];
    if (s is! String || s.length > 64 || o is! String || !AuthorIds.isValid(o) || l is! String || !isValidAgentLocalId(l) ||
        n is! String || n.length > maxAvatarName * 4 || k is! String || k.length > 64 || sig is! String || sig.length > 128) {
      throw const FormatException('an attestation is malformed');
    }
    if (g != null && (g is! List || g.length > maxGrants)) throw const FormatException('an attestation\'s grants are malformed');
    final Uint8List key, signature;
    try {
      key = base64Url.decode(k);
      signature = base64Url.decode(sig);
    } on FormatException {
      throw const FormatException('an attestation\'s key or signature is malformed');
    }
    return AgentAttestation(
        sessionId: s, owner: o, localId: l, name: n, publicKey: key, signature: signature,
        grants: g == null ? null : [for (final x in g as List) _grant(x)]);
  }

  static Grant _grant(Object? x) {
    if (x is! Map) throw const FormatException('a grant is not an object');
    final c = x['capability'] is String ? Capability.byWire(x['capability'] as String) : null;
    final s = x['scope'];
    if (c == null || s is! String || !NodeIds.isValid(s)) throw const FormatException('a grant is malformed');
    return Grant(c, s);
  }
}

/// One agent registered now (its owner is connected): who owns it, its name and the grants its owner gave it.
class AgentRecord {
  AgentRecord(this.attestation) : requested = attestation.grants == null ? null : (Permissions()..set(attestation.agent, attestation.grants!));
  final AgentAttestation attestation;

  /// The owner's limits as a permission set (null: none beyond the owner's own).
  final Permissions? requested;

  String get id => attestation.agent;
  String get owner => attestation.owner;
  String get name => attestation.name;
}

/// The host's agents: live registrations (in memory: an owner registers its agents again after a reconnect) and
/// which member owns each agent id that ever joined (kept with the session, so dedupe and undo survive a restart;
/// at most [maxAgentIdsPerOwner] per owner). The host's cap on an agent, and its removal, hold for every agent of
/// that owner: the cap is set on one agent id ([capOf]), so a new local id doesn't get round it.
class AgentRegistry {
  final _records = <String, AgentRecord>{};
  final _owners = <String, String>{};
  final _byOwner = <String, Set<String>>{};

  /// Which member owns each agent id the session has seen.
  Map<String, String> get owners => Map.unmodifiable(_owners);

  /// Every live registration.
  Iterable<AgentRecord> get records => _records.values;

  AgentRecord? operator [](String agent) => _records[agent];

  /// The owner of agent [agent] (registered now or known from before), or null when it is no agent.
  String? ownerOf(String agent) => _records[agent]?.owner ?? _owners[agent];

  /// The agents [owner] has registered now.
  List<AgentRecord> agentsOf(String owner) => [for (final r in _records.values) if (r.owner == owner) r];

  /// Every agent id [owner] ever had.
  Iterable<String> idsOf(String owner) => List.unmodifiable(_byOwner[owner] ?? const <String>{});

  /// Records that [agent] belongs to [owner]; false when it already belongs to someone else.
  bool remember(String agent, String owner) {
    final had = _owners[agent];
    if (had != null) return had == owner;
    _owners[agent] = owner;
    (_byOwner[owner] ??= {}).add(agent);
    return true;
  }

  /// Forgets every agent id of [owner] (the host forgot the member); returns them.
  List<String> forgetOwner(String owner) {
    final ids = (_byOwner.remove(owner) ?? const <String>{}).toList();
    for (final id in ids) {
      _owners.remove(id);
      _records.remove(id);
    }
    return ids;
  }

  /// The id whose grants are [agent]'s cap from the host: its own when it has one, else that of another agent of
  /// its owner ([owner] when [agent] isn't remembered yet), as a cap or removal holds for every agent of an owner;
  /// null when none is capped.
  String? capOf(Permissions permissions, String agent, {String? owner}) {
    if (permissions.isKnown(agent)) return agent;
    final o = owner ?? ownerOf(agent);
    return o == null ? null : ownerCap(permissions, o);
  }

  /// The agent id of [owner]'s that holds the host's cap on its agents, or null when none is capped.
  String? ownerCap(Permissions permissions, String owner) {
    for (final id in _byOwner[owner] ?? const <String>{}) {
      if (permissions.isKnown(id)) return id;
    }
    return null;
  }

  /// Whether the host removed [agent] (or another agent of its owner): its cap has no `view`.
  bool removed(Permissions permissions, String agent, {String? owner}) {
    final cap = capOf(permissions, agent, owner: owner);
    return cap != null && !permissions.canView(cap);
  }

  void put(AgentRecord r) => _records[r.id] = r;

  AgentRecord? remove(String agent) => _records.remove(agent);

  void clear() {
    _records.clear();
  }

  /// Whether [agent] may use [capability] at [node]: its owner may, the owner's own limits for it allow it, and the
  /// host's cap (grants set by an `access` op on it or on another agent of its owner, [capOf]) allows it.
  bool allows(Permissions permissions, CollabTree tree, String agent, Capability capability, String? node) {
    final r = _records[agent];
    final owner = ownerOf(agent);
    if (owner == null) return false;
    if (!permissions.allows(tree, owner, capability, node)) return false;
    final req = r?.requested;
    if (req != null && !req.allows(tree, agent, capability, node)) return false;
    final cap = capOf(permissions, agent);
    if (cap != null && !permissions.allows(tree, cap, capability, node)) return false;
    return true;
  }

  /// [agent]'s grants as they stand: its owner's, narrowed by the owner's limits and the host's cap (for showing).
  List<Grant> effectiveGrants(Permissions permissions, CollabTree tree, String agent) {
    final owner = ownerOf(agent);
    if (owner == null) return const [];
    return [
      for (final g in permissions.grantsOf(owner))
        if (allows(permissions, tree, agent, g.capability, g.scope)) g,
    ];
  }
}
