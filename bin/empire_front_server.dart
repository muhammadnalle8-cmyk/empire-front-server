import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

/// Empire Front: Conquest — Complete Production Game Server:
/// 1. Public Stage Matchmaking (12s countdown + Automatic AI Backfill)
/// 2. Private Friend Rooms with 6-Character Room Codes (Create / Join / Host Start)
/// 3. Real-Time PvP Action Relay + Rank-Priority Country Flag Resolution
/// 4. WebRTC Voice Signaling (All + Strictly Private Allies-Only Team Channel)
/// 5. Persistent Cloud Save Sync & Restore + Global/Country Leaderboards + Clans
///
/// Run locally:   dart run server/bin/empire_front_server.dart
/// Deploy cloud:  PORT=8080 dart run server/bin/empire_front_server.dart
void main(List<String> args) async {
  final port = int.tryParse(Platform.environment['PORT'] ?? '') ?? 8080;
  final server = EmpireFrontServer();
  await server.start(port: port);
}

const List<String> _kAllFlagIds = [
  'krd', 'irq', 'usa', 'gbr', 'fra', 'deu', 'ita', 'esp', 'tur', 'irn',
  'sau', 'are', 'egy', 'pse', 'syr', 'jor', 'lbn', 'kwt', 'qat', 'rus',
  'ukr', 'chn', 'jpn', 'kor', 'ind', 'bra', 'arg', 'mex', 'can', 'aus',
  'swe', 'nor', 'che', 'grc', 'nld', 'pol', 'prt', 'mar', 'dza', 'nga',
  'bel', 'aut', 'pak',
];

const List<int> _kEmpireColors = [
  0xFF00B8FF,
  0xFFFF3B5C,
  0xFF2CE67A,
  0xFFA855F7,
  0xFFFF9F1C,
  0xFFFFD60A,
  0xFFFF4D9E,
  0xFF14B8A6,
  0xFF84CC16,
  0xFFFB7185,
  0xFF6366F1,
  0xFFE879F9,
];

const String _kRoomCodeChars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

class _ConnectedClient {
  final String clientId;
  final WebSocket socket;
  String? roomId;
  int? armyId;
  String playerName = 'Commander';
  String preferredFlagId = 'usa';
  String assignedFlagId = 'usa';
  bool hasFlagPack = false;
  int commanderRank = 1;
  int colorHex = 0xFF00B8FF;
  String emblem = '';
  String avatarId = 'av_commander';
  String avatarFrameId = 'frame_none';
  int queuedStageNumber = 0;
  String micMode = 'off';
  bool isSpeaking = false;

  _ConnectedClient(this.clientId, this.socket);

  void send(Map<String, dynamic> msg) {
    try {
      if (socket.readyState == WebSocket.open) {
        socket.add(jsonEncode(msg));
      }
    } catch (_) {}
  }

  Map<String, dynamic> toLobbyJson({required bool isHost}) => {
        'clientId': clientId,
        'armyId': armyId,
        'name': playerName,
        'flagId': assignedFlagId,
        'hasFlagPack': hasFlagPack,
        'rank': commanderRank,
        'stageNumber': queuedStageNumber,
        'colorHex': colorHex,
        'emblem': emblem,
        'avatarId': avatarId,
        'avatarFrameId': avatarFrameId,
        'isHost': isHost,
      };
}

class _GameRoom {
  final String roomId;
  final String? roomCode; // Non-null ONLY for Private Friend Rooms!
  String? hostClientId;
  final int stageNumber;
  final String mapId;
  final String teamMode; // 'ffa' | '2v2_allies' | '1v1_duel'
  int maxPlayers;
  final List<_ConnectedClient> humans = [];
  bool started = false;
  int countdownSec = 12;
  Timer? countdownTimer;
  final math.Random rng = math.Random();
  final Map<int, Set<int>> alliances = {};

  bool get isPrivate => roomCode != null;

  /// 3-Stage Smart Expanding Matchmaking Phase:
  /// - Phase 1 (12..9s): Exact same stage (`same_stage`)
  /// - Phase 2 (8..5s): Nearby stages within ±35 (`nearby_stages`)
  /// - Phase 3 (4..0s): Global cross-stage pool (`global_match`)
  int get matchPhase {
    if (isPrivate || countdownSec > 8) return 1;
    if (countdownSec > 4) return 2;
    return 3;
  }

  String get matchPhaseName {
    switch (matchPhase) {
      case 1:
        return 'same_stage';
      case 2:
        return 'nearby_stages';
      default:
        return 'global_match';
    }
  }

  _GameRoom({
    required this.roomId,
    this.roomCode,
    this.hostClientId,
    required this.stageNumber,
    required this.mapId,
    this.teamMode = 'ffa',
    required this.maxPlayers,
  });

  void broadcast(Map<String, dynamic> msg, {String? exceptClientId}) {
    for (final c in humans) {
      if (c.clientId != exceptClientId) {
        c.send(msg);
      }
    }
  }

  List<Map<String, dynamic>> lobbyPlayersJson() =>
      humans.map((h) => h.toLobbyJson(isHost: h.clientId == hostClientId)).toList();

  void dispose() {
    countdownTimer?.cancel();
  }
}

class EmpireFrontServer {
  HttpServer? _httpServer;
  final Map<String, _ConnectedClient> _clients = {};
  final Map<String, _GameRoom> _rooms = {};
  final Map<String, _GameRoom> _privateRoomsByCode = {};
  int _nextClientSeq = 1;
  int _nextRoomSeq = 1;
  final math.Random _codeRng = math.Random();

  // Persistent Cloud Store: accounts/saves, leaderboard profiles, clans, friends & chats
  final Map<String, Map<String, dynamic>> _cloudSaves = {};
  final Map<String, Map<String, dynamic>> _profiles = {};
  final Map<String, Map<String, dynamic>> _clans = {};
  final Map<String, Set<String>> _friends = {};
  final Map<String, Set<String>> _incomingRequests = {};
  final Map<String, List<Map<String, dynamic>>> _chats = {}; // sortedPairKey -> messages
  final Map<String, List<Map<String, dynamic>>> _clanChats = {}; // clanId -> messages
  final Map<String, List<Map<String, dynamic>>> _globalChats = {}; // 'global' | 'kurdish' -> messages
  final Map<String, Map<String, dynamic>> _clanSeasonScores = {}; // clanId -> weekly points
  int _clanSeasonWeek = 0;
  final Map<String, Map<String, dynamic>> _tournamentScores = {}; // accountId -> entry
  final Map<String, Set<String>> _referrals = {}; // inviterCode -> set of redeemerAccountIds
  final Map<String, List<Map<String, dynamic>>> _gemGifts = {}; // recipientAccountId -> gifts
  final Map<String, String> _authIdentityIndex = {}; // 'apple:<sub/uid>' | 'google:<uid>' -> accountId
  final List<Map<String, dynamic>> _clanWarLog = [];
  late final File _storeFile;

  int get port => _httpServer?.port ?? 0;
  int get onlineCount => _clients.length;
  int get activeRoomCount => _rooms.length;

  EmpireFrontServer({String? dataPath}) {
    _storeFile = File(
      dataPath ??
          Platform.environment['DATA_PATH'] ??
          'server/data/store.json',
    );
    _loadStore();
  }

  void _loadStore() {
    try {
      if (_storeFile.existsSync()) {
        final decoded = jsonDecode(_storeFile.readAsStringSync()) as Map<String, dynamic>;
        final cs = decoded['cloudSaves'] as Map<String, dynamic>? ?? {};
        cs.forEach((k, v) => _cloudSaves[k] = Map<String, dynamic>.from(v as Map));
        final pr = decoded['profiles'] as Map<String, dynamic>? ?? {};
        pr.forEach((k, v) => _profiles[k] = Map<String, dynamic>.from(v as Map));
        final cl = decoded['clans'] as Map<String, dynamic>? ?? {};
        cl.forEach((k, v) => _clans[k] = Map<String, dynamic>.from(v as Map));
        final fr = decoded['friends'] as Map<String, dynamic>? ?? {};
        fr.forEach((k, v) => _friends[k] = (v as List).map((e) => e.toString()).toSet());
        final ir = decoded['incomingRequests'] as Map<String, dynamic>? ?? {};
        ir.forEach((k, v) => _incomingRequests[k] = (v as List).map((e) => e.toString()).toSet());
        final ch = decoded['chats'] as Map<String, dynamic>? ?? {};
        ch.forEach((k, v) {
          _chats[k] = (v as List)
              .map((e) => Map<String, dynamic>.from(e as Map))
              .toList();
        });
        final wl = decoded['clanWarLog'] as List? ?? const [];
        _clanWarLog.addAll(wl.map((e) => Map<String, dynamic>.from(e as Map)));
        final cc = decoded['clanChats'] as Map<String, dynamic>? ?? {};
        cc.forEach((k, v) {
          _clanChats[k] = (v as List)
              .map((e) => Map<String, dynamic>.from(e as Map))
              .toList();
        });
        final gc = decoded['globalChats'] as Map<String, dynamic>? ?? {};
        gc.forEach((k, v) {
          _globalChats[k] = (v as List)
              .map((e) => Map<String, dynamic>.from(e as Map))
              .toList();
        });
        _clanSeasonWeek = (decoded['clanSeasonWeek'] as num?)?.toInt() ?? 0;
        final csc = decoded['clanSeasonScores'] as Map<String, dynamic>? ?? {};
        csc.forEach((k, v) => _clanSeasonScores[k] = Map<String, dynamic>.from(v as Map));
        final ts = decoded['tournamentScores'] as Map<String, dynamic>? ?? {};
        ts.forEach((k, v) => _tournamentScores[k] = Map<String, dynamic>.from(v as Map));
        final rf = decoded['referrals'] as Map<String, dynamic>? ?? {};
        rf.forEach((k, v) => _referrals[k] = (v as List).map((e) => e.toString()).toSet());
        final gg = decoded['gemGifts'] as Map<String, dynamic>? ?? {};
        gg.forEach((k, v) {
          _gemGifts[k] = (v as List)
              .map((e) => Map<String, dynamic>.from(e as Map))
              .toList();
        });
        final ai = decoded['authIdentityIndex'] as Map<String, dynamic>? ?? {};
        ai.forEach((k, v) => _authIdentityIndex[k] = v.toString());
      }
    } catch (_) {}

    // Ensure rich starter clans, leaderboard & weekly tournament roster exist!
    for (final c in _seedClans()) {
      _clans.putIfAbsent(c['id'] as String, () => c);
    }
    for (final p in _seedProfiles()) {
      _profiles.putIfAbsent(p['accountId'] as String, () => p);
    }
    if (_tournamentScores.isEmpty) {
      for (final t in _seedTournament()) {
        _tournamentScores[t['accountId'] as String] = t;
      }
    }
    _ensureCurrentClanSeasonWeek();
    _seedGlobalChatsIfEmpty();
  }

  int _currentIsoWeekNumber() {
    final now = DateTime.now().toUtc();
    final epoch = DateTime.utc(2026, 1, 5); // Monday anchor
    final days = now.difference(epoch).inDays;
    return (days >= 0 ? (days ~/ 7) : 0) + 1;
  }

  void _ensureCurrentClanSeasonWeek() {
    final cur = _currentIsoWeekNumber();
    if (_clanSeasonWeek != cur || _clanSeasonScores.isEmpty) {
      _clanSeasonWeek = cur;
      _clanSeasonScores.clear();
      final seedPts = {
        'clan_world_elite': 1420,
        'clan_titans': 1180,
        'clan_apex': 890,
        'clan_nova': 640,
      };
      for (final c in _clans.values) {
        final cid = (c['id'] as String?) ?? '';
        if (cid.isEmpty) continue;
        _clanSeasonScores[cid] = {
          'clanId': cid,
          'tag': c['tag'] ?? 'CLN',
          'name': c['name'] ?? 'Clan',
          'flagId': c['flagId'] ?? 'usa',
          'colorHex': c['colorHex'] ?? 0xFFFFD60A,
          'weeklyPoints': seedPts[cid] ?? 120,
          'warsWon': ((seedPts[cid] ?? 120) ~/ 180).clamp(1, 20),
        };
      }
    }
  }

  void _seedGlobalChatsIfEmpty() {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    _globalChats.putIfAbsent('kurdish', () => [
      {
        'id': 'gc_k1',
        'channel': 'kurdish',
        'fromId': 'seed_4',
        'senderName': 'Tariq',
        'senderClanTag': 'TITN',
        'senderFlagId': 'irq',
        'senderAvatarId': 'av_eagle_general',
        'senderCustomAvatarBase64': '',
        'senderRankPoints': 2490,
        'senderWinStreak': 3,
        'kind': 'text',
        'text': 'سڵاو فەرماندەکان! کێ ئامادەیە بۆ شەڕی ٢×٢ هاوپەیمان؟ ⚔️🔥',
        'sentAt': nowIso,
      },
      {
        'id': 'gc_k2',
        'channel': 'kurdish',
        'fromId': 'seed_1',
        'senderName': 'Marcus',
        'senderClanTag': 'PRO',
        'senderFlagId': 'usa',
        'senderAvatarId': 'av_eagle_general',
        'senderCustomAvatarBase64': '',
        'senderRankPoints': 4350,
        'senderWinStreak': 6,
        'kind': 'text',
        'text': 'کلانی [PRO] پێشەنگی جەنگی هەفتانەیە — بەخێربێن بۆ بەرەی ئیمپراتۆریەت! 👑🌍',
        'sentAt': nowIso,
      },
    ]);
    _globalChats.putIfAbsent('persian', () => [
      {
        'id': 'gc_fa1',
        'channel': 'persian',
        'fromId': 'seed_3',
        'senderName': 'Kenji',
        'senderClanTag': 'NOVA',
        'senderFlagId': 'irn',
        'senderAvatarId': 'av_inferno_lord',
        'senderCustomAvatarBase64': '',
        'senderRankPoints': 2980,
        'senderWinStreak': 3,
        'kind': 'text',
        'text': 'سلام فرمانده‌ها! چه کسی برای نبرد ۲×۲ متحد آماده است؟ ⚔️🔥',
        'sentAt': nowIso,
      },
    ]);
    _globalChats.putIfAbsent('turkish', () => [
      {
        'id': 'gc_tr1',
        'channel': 'turkish',
        'fromId': 'seed_5',
        'senderName': 'CommanderX',
        'senderClanTag': 'PRO',
        'senderFlagId': 'tur',
        'senderAvatarId': 'av_commander',
        'senderCustomAvatarBase64': '',
        'senderRankPoints': 2150,
        'senderWinStreak': 3,
        'kind': 'text',
        'text': 'Selam Komutanlar! 2v2 Müttefik savaşına hazır olan var mı? ⚔️🔥',
        'sentAt': nowIso,
      },
    ]);
    _globalChats.putIfAbsent('arabic', () => [
      {
        'id': 'gc_ar1',
        'channel': 'arabic',
        'fromId': 'seed_4',
        'senderName': 'Tariq',
        'senderClanTag': 'TITN',
        'senderFlagId': 'irq',
        'senderAvatarId': 'av_eagle_general',
        'senderCustomAvatarBase64': '',
        'senderRankPoints': 2490,
        'senderWinStreak': 3,
        'kind': 'text',
        'text': 'أهلاً بالقادة! من جاهز لمعركة ٢×٢ حلفاء الآن؟ ⚔️🔥',
        'sentAt': nowIso,
      },
    ]);
    _globalChats.putIfAbsent('global', () => [
      {
        'id': 'gc_g1',
        'channel': 'global',
        'fromId': 'seed_1',
        'senderName': 'Marcus',
        'senderClanTag': 'PRO',
        'senderFlagId': 'usa',
        'senderAvatarId': 'av_eagle_general',
        'senderCustomAvatarBase64': '',
        'senderRankPoints': 4350,
        'senderWinStreak': 6,
        'kind': 'text',
        'text': 'Welcome Commanders! Who wants a 2v2 Co-Op match on Europe? ⚔️🌍',
        'sentAt': nowIso,
      },
      {
        'id': 'gc_g2',
        'channel': 'global',
        'fromId': 'seed_2',
        'senderName': 'Arthur',
        'senderClanTag': 'APEX',
        'senderFlagId': 'gbr',
        'senderAvatarId': 'av_shadow_ops',
        'senderCustomAvatarBase64': '',
        'senderRankPoints': 3620,
        'senderWinStreak': 4,
        'kind': 'text',
        'text': 'Apex Vanguard is recruiting active players for Weekly Clan Wars! 🏆💎',
        'sentAt': nowIso,
      },
    ]);
  }

  void _saveStore() {
    try {
      if (!_storeFile.parent.existsSync()) {
        _storeFile.parent.createSync(recursive: true);
      }
      _storeFile.writeAsStringSync(jsonEncode({
        'cloudSaves': _cloudSaves,
        'profiles': _profiles,
        'clans': _clans,
        'friends': _friends.map((k, v) => MapEntry(k, v.toList())),
        'incomingRequests': _incomingRequests.map((k, v) => MapEntry(k, v.toList())),
        'chats': _chats,
        'clanChats': _clanChats,
        'globalChats': _globalChats,
        'clanSeasonWeek': _clanSeasonWeek,
        'clanSeasonScores': _clanSeasonScores,
        'tournamentScores': _tournamentScores,
        'referrals': _referrals.map((k, v) => MapEntry(k, v.toList())),
        'gemGifts': _gemGifts,
        'authIdentityIndex': _authIdentityIndex,
        'clanWarLog': _clanWarLog,
      }));
    } catch (_) {}
  }

  List<Map<String, dynamic>> _seedClans() => [
        {
          'id': 'clan_titans',
          'tag': 'TITN',
          'name': 'Iron Titans',
          'flagId': 'usa',
          'colorHex': 0xFFFFD60A,
          'membersCount': 18,
          'totalPoints': 42800,
        },
        {
          'id': 'clan_apex',
          'tag': 'APEX',
          'name': 'Apex Vanguard',
          'flagId': 'gbr',
          'colorHex': 0xFF00B8FF,
          'membersCount': 14,
          'totalPoints': 31400,
        },
        {
          'id': 'clan_nova',
          'tag': 'NOVA',
          'name': 'Nova Empire',
          'flagId': 'jpn',
          'colorHex': 0xFF2CE67A,
          'membersCount': 12,
          'totalPoints': 27900,
        },
        {
          'id': 'clan_world_elite',
          'tag': 'PRO',
          'name': 'Global Conquerors',
          'flagId': 'deu',
          'colorHex': 0xFFFF3B5C,
          'membersCount': 22,
          'totalPoints': 51200,
        },
      ];

  List<Map<String, dynamic>> _seedProfiles() => [
        {'accountId': 'seed_1', 'name': 'Marcus', 'clanTag': 'PRO', 'flagId': 'usa', 'rankPoints': 4350, 'wins': 84, 'matches': 108, 'stars': 210, 'stagesCleared': 82, 'avatarId': 'av_eagle_general', 'equippedMapThemeId': 'map_marble', 'equippedUnitSkinId': 'unit_gold_tanks', 'equippedEmblemId': 'emb_crown', 'hasFlagTerritoryPack': true, 'equippedDefenseSystemId': 'def_solar_prism', 'equippedDefenseLevel': 5, 'equippedShipSkinId': 'ship_crimson_carrier', 'equippedShipLevel': 5, 'equippedAirstrikeSkinId': 'air_cryo_viper', 'equippedAirstrikeLevel': 5, 'equippedMissileSkinId': 'missile_imperial_solar', 'equippedMissileLevel': 5},
        {'accountId': 'seed_2', 'name': 'Arthur', 'clanTag': 'APEX', 'flagId': 'gbr', 'rankPoints': 3620, 'wins': 67, 'matches': 92, 'stars': 185, 'stagesCleared': 69, 'avatarId': 'av_shadow_ops', 'equippedMapThemeId': 'map_satellite', 'equippedUnitSkinId': 'unit_plasma_jets', 'equippedEmblemId': 'emb_eagle', 'hasFlagTerritoryPack': true, 'equippedDefenseSystemId': 'def_tesla_spire', 'equippedDefenseLevel': 5, 'equippedShipSkinId': 'ship_dreadnought', 'equippedShipLevel': 4, 'equippedAirstrikeSkinId': 'air_golden_falcon', 'equippedAirstrikeLevel': 5, 'equippedMissileSkinId': 'missile_quantum', 'equippedMissileLevel': 4},
        {'accountId': 'seed_3', 'name': 'Kenji', 'clanTag': 'NOVA', 'flagId': 'jpn', 'rankPoints': 2980, 'wins': 52, 'matches': 74, 'stars': 152, 'stagesCleared': 56, 'avatarId': 'av_inferno_lord', 'equippedMapThemeId': 'map_atlas', 'equippedUnitSkinId': 'unit_shadow_drones', 'equippedEmblemId': 'emb_bolt', 'hasFlagTerritoryPack': true, 'equippedDefenseSystemId': 'def_iron_dome', 'equippedDefenseLevel': 4, 'equippedShipSkinId': 'ship_cyber', 'equippedShipLevel': 4, 'equippedAirstrikeSkinId': 'air_shadow_b2', 'equippedAirstrikeLevel': 4, 'equippedMissileSkinId': 'missile_hellfire', 'equippedMissileLevel': 4},
        {'accountId': 'seed_4', 'name': 'Tariq', 'clanTag': 'TITN', 'flagId': 'irq', 'rankPoints': 2490, 'wins': 44, 'matches': 65, 'stars': 128, 'stagesCleared': 48, 'avatarId': 'av_eagle_general', 'equippedMapThemeId': 'map_obsidian', 'equippedUnitSkinId': 'unit_crimson_missile', 'equippedEmblemId': 'emb_eagle', 'hasFlagTerritoryPack': true, 'equippedDefenseSystemId': 'def_gold_bastion', 'equippedDefenseLevel': 4, 'equippedShipSkinId': 'ship_crimson_carrier', 'equippedShipLevel': 3, 'equippedAirstrikeSkinId': 'air_golden_falcon', 'equippedAirstrikeLevel': 4, 'equippedMissileSkinId': 'missile_hellfire', 'equippedMissileLevel': 4},
        {'accountId': 'seed_5', 'name': 'CommanderX', 'clanTag': 'PRO', 'flagId': 'deu', 'rankPoints': 2150, 'wins': 39, 'matches': 58, 'stars': 114, 'stagesCleared': 42, 'avatarId': 'av_commander', 'equippedMapThemeId': 'map_satellite', 'equippedUnitSkinId': 'unit_gold_tanks', 'equippedEmblemId': 'emb_bolt', 'hasFlagTerritoryPack': true, 'equippedDefenseSystemId': 'def_hex_dome', 'equippedDefenseLevel': 4, 'equippedShipSkinId': 'ship_dreadnought', 'equippedShipLevel': 3, 'equippedAirstrikeSkinId': 'air_shadow_b2', 'equippedAirstrikeLevel': 3, 'equippedMissileSkinId': 'missile_quantum', 'equippedMissileLevel': 3},
        {'accountId': 'seed_6', 'name': 'Lucas', 'clanTag': 'APEX', 'flagId': 'fra', 'rankPoints': 1740, 'wins': 31, 'matches': 49, 'stars': 95, 'stagesCleared': 36, 'avatarId': 'av_shadow_ops', 'equippedMapThemeId': 'map_atlas', 'equippedUnitSkinId': 'unit_shadow_drones', 'equippedEmblemId': 'emb_bolt'},
        {'accountId': 'seed_7', 'name': 'Sakura', 'clanTag': 'NOVA', 'flagId': 'jpn', 'rankPoints': 1420, 'wins': 26, 'matches': 41, 'stars': 80, 'stagesCleared': 31, 'avatarId': 'av_commander', 'equippedMapThemeId': 'map_obsidian', 'equippedUnitSkinId': 'unit_plasma_jets', 'equippedEmblemId': 'emb_none'},
        {'accountId': 'seed_8', 'name': 'Matteo', 'clanTag': 'TITN', 'flagId': 'ita', 'rankPoints': 1120, 'wins': 22, 'matches': 36, 'stars': 68, 'stagesCleared': 26, 'avatarId': 'av_eagle_general', 'equippedMapThemeId': 'map_obsidian', 'equippedUnitSkinId': 'unit_classic', 'equippedEmblemId': 'emb_bolt'},
        {'accountId': 'seed_9', 'name': 'Carlos', 'clanTag': 'PRO', 'flagId': 'esp', 'rankPoints': 890, 'wins': 17, 'matches': 29, 'stars': 55, 'stagesCleared': 21, 'avatarId': 'av_inferno_lord', 'equippedMapThemeId': 'map_obsidian', 'equippedUnitSkinId': 'unit_classic', 'equippedEmblemId': 'emb_none'},
        {'accountId': 'seed_10', 'name': 'Zayd', 'clanTag': 'APEX', 'flagId': 'sau', 'rankPoints': 710, 'wins': 14, 'matches': 24, 'stars': 43, 'stagesCleared': 17, 'avatarId': 'av_commander', 'equippedMapThemeId': 'map_obsidian', 'equippedUnitSkinId': 'unit_classic', 'equippedEmblemId': 'emb_none'},
        {'accountId': 'seed_11', 'name': 'Elena', 'clanTag': 'NOVA', 'flagId': 'bra', 'rankPoints': 520, 'wins': 11, 'matches': 20, 'stars': 34, 'stagesCleared': 14, 'avatarId': 'av_shadow_ops', 'equippedMapThemeId': 'map_obsidian', 'equippedUnitSkinId': 'unit_classic', 'equippedEmblemId': 'emb_none'},
        {'accountId': 'seed_12', 'name': 'Leonidas', 'clanTag': 'PRO', 'flagId': 'grc', 'rankPoints': 380, 'wins': 8, 'matches': 16, 'stars': 26, 'stagesCleared': 10, 'avatarId': 'av_eagle_general', 'equippedMapThemeId': 'map_obsidian', 'equippedUnitSkinId': 'unit_classic', 'equippedEmblemId': 'emb_none'},
        {'accountId': 'seed_13', 'name': 'Liam', 'clanTag': 'TITN', 'flagId': 'can', 'rankPoints': 240, 'wins': 5, 'matches': 11, 'stars': 19, 'stagesCleared': 7, 'avatarId': 'av_commander', 'equippedMapThemeId': 'map_obsidian', 'equippedUnitSkinId': 'unit_classic', 'equippedEmblemId': 'emb_none'},
        {'accountId': 'seed_14', 'name': 'Omar', 'clanTag': 'APEX', 'flagId': 'egy', 'rankPoints': 150, 'wins': 3, 'matches': 8, 'stars': 12, 'stagesCleared': 5, 'avatarId': 'av_commander', 'equippedMapThemeId': 'map_obsidian', 'equippedUnitSkinId': 'unit_classic', 'equippedEmblemId': 'emb_none'},
        {'accountId': 'seed_15', 'name': 'Sven', 'clanTag': 'NOVA', 'flagId': 'swe', 'rankPoints': 85, 'wins': 2, 'matches': 5, 'stars': 7, 'stagesCleared': 3, 'avatarId': 'av_commander', 'equippedMapThemeId': 'map_obsidian', 'equippedUnitSkinId': 'unit_classic', 'equippedEmblemId': 'emb_none'},
      ];

  List<Map<String, dynamic>> _seedTournament() => [
        {'accountId': 'seed_1', 'name': 'Marcus', 'clanTag': 'PRO', 'flagId': 'usa', 'trophies': 640, 'wins': 6},
        {'accountId': 'seed_2', 'name': 'Arthur', 'clanTag': 'APEX', 'flagId': 'gbr', 'trophies': 520, 'wins': 5},
        {'accountId': 'seed_3', 'name': 'Kenji', 'clanTag': 'NOVA', 'flagId': 'jpn', 'trophies': 410, 'wins': 4},
        {'accountId': 'seed_4', 'name': 'Tariq', 'clanTag': 'TITN', 'flagId': 'irq', 'trophies': 330, 'wins': 3},
        {'accountId': 'seed_5', 'name': 'CommanderX', 'clanTag': 'PRO', 'flagId': 'deu', 'trophies': 220, 'wins': 2},
        {'accountId': 'seed_6', 'name': 'Lucas', 'clanTag': 'APEX', 'flagId': 'fra', 'trophies': 130, 'wins': 1},
      ];

  Future<void> start({int port = 8080, InternetAddress? address}) async {
    _httpServer = await HttpServer.bind(
      address ?? InternetAddress.anyIPv4,
      port,
    );
    stdout.writeln(
      '🚀 Empire Front Online Server listening on ws://0.0.0.0:${_httpServer!.port}/ws',
    );
    _httpServer!.listen(_handleRequest);
  }

  Future<void> stop() async {
    for (final r in _rooms.values) {
      r.dispose();
    }
    _rooms.clear();
    _privateRoomsByCode.clear();
    for (final c in _clients.values.toList()) {
      await c.socket.close();
    }
    _clients.clear();
    await _httpServer?.close(force: true);
    _httpServer = null;
  }

  Future<void> _handleRequest(HttpRequest req) async {
    req.response.headers.set('Access-Control-Allow-Origin', '*');
    req.response.headers.set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
    req.response.headers.set('Access-Control-Allow-Headers', 'Content-Type');
    if (req.method == 'OPTIONS') {
      req.response.statusCode = HttpStatus.noContent;
      await req.response.close();
      return;
    }

    final path = req.uri.path;

    if (path == '/health') {
      return _sendJson(req, {
        'ok': true,
        'onlinePlayers': _clients.length,
        'activeRooms': _rooms.length,
        'privateRooms': _privateRoomsByCode.length,
        'clans': _clans.length,
      });
    }

    if (path == '/' || path == '/support') {
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentType = ContentType.html;
      req.response.write('''<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Empire Front: Conquest — Support</title>
<style>
body{margin:0;background:#040A17;color:#E2E8F0;font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;line-height:1.6}
.wrap{max-width:740px;margin:40px auto;padding:28px;background:#0B162C;border:1px solid #1E3A5F;border-radius:18px}
h1{color:#FFD60A;margin-top:0}h2{color:#38BDF8}a{color:#2CE67A}
.badge{display:inline-block;background:#102542;border:1px solid #38BDF8;padding:4px 10px;border-radius:999px;font-size:13px;color:#7DD3FC}
</style>
</head>
<body><div class="wrap">
<span class="badge">Empire Front: Conquest</span>
<h1>Player Support &amp; Help Center</h1>
<p>Welcome to the official support page for <strong>Empire Front: Conquest</strong> — Real-Time Territory Strategy Game for iOS and Android.</p>
<h2>Need Help?</h2>
<ul>
<li><strong>Account &amp; Cloud Sync:</strong> Save or restore your progress anytime using your Commander ID inside the Profile tab.</li>
<li><strong>In-App Purchases:</strong> All purchases are securely processed by Apple App Store or Google Play. Tap <em>Restore Purchases</em> in the Shop tab if you reinstall the app.</li>
<li><strong>Report a Bug or Player:</strong> Contact our support team directly by email and include your Commander ID.</li>
</ul>
<h2>Contact Us</h2>
<p>Email: <a href="mailto:muhammadnalle8@gmail.com">muhammadnalle8@gmail.com</a></p>
<p><a href="/privacy">View Privacy Policy</a></p>
</div></body></html>''');
      await req.response.close();
      return;
    }

    if (path == '/privacy') {
      req.response.statusCode = HttpStatus.ok;
      req.response.headers.contentType = ContentType.html;
      req.response.write('''<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Empire Front: Conquest — Privacy Policy</title>
<style>
body{margin:0;background:#040A17;color:#E2E8F0;font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;line-height:1.65}
.wrap{max-width:760px;margin:40px auto;padding:28px;background:#0B162C;border:1px solid #1E3A5F;border-radius:18px}
h1{color:#FFD60A;margin-top:0}h2{color:#38BDF8}a{color:#2CE67A}
</style>
</head>
<body><div class="wrap">
<h1>Privacy Policy — Empire Front: Conquest</h1>
<p><em>Last updated: December 2026</em></p>
<p>Empire Front: Conquest respects your privacy. This policy explains what limited gameplay information we process to provide multiplayer matches, leaderboards, clans, and optional chat features.</p>
<h2>1. Information We Collect</h2>
<ul>
<li><strong>Gameplay Profile:</strong> Your chosen Commander display name, country flag selection, clan tag, rank points, campaign progress, and an anonymous generated Commander ID (e.g., <code>EF-XXXX</code>). No email or real name is required to play.</li>
<li><strong>Optional Custom Avatar:</strong> If you choose a profile image from your photo library, it is resized locally and stored solely to display your avatar inside the game.</li>
<li><strong>Optional Chat &amp; Voice:</strong> Messages, emoji reactions, and optional voice notes sent in Friend, Clan, or World Chat are transmitted through our game server to deliver them to other players. Microphone access is used strictly when you activate voice chat or record a voice note.</li>
<li><strong>In-App Purchases:</strong> Payments are processed exclusively by Apple App Store / Google Play. We never collect or store your payment card details.</li>
</ul>
<h2>2. How We Use Information</h2>
<p>We use gameplay data solely to run real-time multiplayer matches, sync your game progress across devices, display leaderboards and clan rankings, and prevent abuse. We do <strong>not</strong> sell your personal data and do <strong>not</strong> track you across third-party apps or websites.</p>
<h2>3. Data Deletion &amp; Contact</h2>
<p>You may request deletion of your Commander ID and associated cloud save or chat data at any time by emailing <a href="mailto:muhammadnalle8@gmail.com">muhammadnalle8@gmail.com</a>.</p>
<p><a href="/support">Back to Support</a></p>
</div></body></html>''');
      await req.response.close();
      return;
    }

    // --- PLAYER-TO-PLAYER GEM GIFTING API ---
    if (path == '/api/gifts/send' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final fromId = ((body['fromId'] as String?) ?? '').trim();
      final fromName = ((body['fromName'] as String?) ?? 'Commander').trim();
      final fromFlagId = ((body['fromFlagId'] as String?) ?? 'usa').trim();
      final toId = ((body['toId'] as String?) ?? '').trim();
      final amount = (body['amount'] as num?)?.toInt() ?? 0;
      final message = ((body['message'] as String?) ?? '').trim();

      if (fromId.isEmpty || toId.isEmpty || fromId == toId || amount < 5 || amount > 10000) {
        return _sendJson(req, {'ok': false, 'error': 'invalid_gift'}, status: 400);
      }

      final gift = {
        'id': 'gift_${DateTime.now().microsecondsSinceEpoch}',
        'fromId': fromId,
        'fromName': fromName.isNotEmpty ? fromName : 'Commander',
        'fromFlagId': fromFlagId,
        'toId': toId,
        'amount': amount,
        'message': message.length > 120 ? message.substring(0, 120) : message,
        'sentAt': DateTime.now().toUtc().toIso8601String(),
        'claimed': false,
      };
      final inbox = _gemGifts.putIfAbsent(toId, () => <Map<String, dynamic>>[]);
      inbox.insert(0, gift);
      if (inbox.length > 50) inbox.removeLast();
      _saveStore();
      return _sendJson(req, {'ok': true, 'gift': gift});
    }

    if (path == '/api/gifts/inbox' && req.method == 'GET') {
      final accountId = (req.uri.queryParameters['accountId'] ?? '').trim();
      final list = _gemGifts[accountId] ?? const <Map<String, dynamic>>[];
      int unclaimedCount = 0;
      int unclaimedGems = 0;
      for (final g in list) {
        if (g['claimed'] != true) {
          unclaimedCount++;
          unclaimedGems += (g['amount'] as num?)?.toInt() ?? 0;
        }
      }
      return _sendJson(req, {
        'ok': true,
        'gifts': list,
        'unclaimedCount': unclaimedCount,
        'unclaimedGems': unclaimedGems,
      });
    }

    if (path == '/api/gifts/claim' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final accountId = ((body['accountId'] as String?) ?? '').trim();
      final giftId = ((body['giftId'] as String?) ?? '').trim();
      final inbox = _gemGifts[accountId];
      if (inbox == null || inbox.isEmpty) {
        return _sendJson(req, {'ok': false, 'error': 'no_gifts'}, status: 404);
      }
      int claimedGems = 0;
      int claimedCount = 0;
      for (final g in inbox) {
        if (g['claimed'] == true) continue;
        if (giftId == 'all' || g['id'] == giftId) {
          g['claimed'] = true;
          claimedGems += (g['amount'] as num?)?.toInt() ?? 0;
          claimedCount++;
        }
      }
      if (claimedCount == 0) {
        return _sendJson(req, {'ok': false, 'error': 'already_claimed'}, status: 400);
      }
      _saveStore();
      return _sendJson(req, {
        'ok': true,
        'claimedGems': claimedGems,
        'claimedCount': claimedCount,
      });
    }

    // --- INVITE FRIENDS REFERRAL API ---
    if (path == '/api/referral/status' && req.method == 'GET') {
      final code = (req.uri.queryParameters['code'] ?? '').trim().toUpperCase();
      final invited = _referrals[code]?.length ?? 0;
      return _sendJson(req, {'ok': true, 'code': code, 'invitedCount': invited});
    }

    if (path == '/api/referral/redeem' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final inviterCode = ((body['inviterCode'] as String?) ?? '').trim().toUpperCase();
      final redeemerId = ((body['redeemerAccountId'] as String?) ?? '').trim().toUpperCase();
      if (!inviterCode.startsWith('EF-') ||
          redeemerId.isEmpty ||
          inviterCode == redeemerId) {
        return _sendJson(req, {'ok': false, 'error': 'invalid_code'}, status: 400);
      }
      final set = _referrals.putIfAbsent(inviterCode, () => <String>{});
      set.add(redeemerId);
      _saveStore();
      return _sendJson(req, {'ok': true, 'invitedCount': set.length});
    }

    // --- CLOUD SAVE SYNC & RESTORE API ---
    if (path == '/api/cloud/sync' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final accountId = (body['accountId'] as String?)?.trim() ?? '';
      if (accountId.isEmpty) {
        return _sendJson(req, {'ok': false, 'error': 'missing_account_id'}, status: 400);
      }
      final nowIso = DateTime.now().toUtc().toIso8601String();
      final saveData = body['save'] as Map<String, dynamic>? ?? {};
      _cloudSaves[accountId] = {
        'accountId': accountId,
        'provider': body['provider'] ?? 'commander',
        'updatedAt': nowIso,
        'save': saveData,
      };
      // Also update public leaderboard profile with full stats, cosmetics & achievements!
      _profiles[accountId] = {
        'accountId': accountId,
        'name': (saveData['playerName'] as String?)?.trim().isNotEmpty == true
            ? saveData['playerName']
            : 'Commander',
        'clanTag': (saveData['clanTag'] as String?) ?? '',
        'flagId': (saveData['selectedFlagId'] as String?) ?? 'usa',
        'avatarId': (saveData['equippedAvatarId'] as String?) ?? 'av_commander',
        'customAvatarBase64': (() {
          final raw = (saveData['customAvatarBase64'] as String?) ?? '';
          return raw.length <= 220000 ? raw : '';
        })(),
        'equippedMapThemeId':
            (saveData['equippedMapThemeId'] as String?) ?? 'map_obsidian',
        'equippedUnitSkinId':
            (saveData['equippedUnitSkinId'] as String?) ?? 'unit_classic',
        'equippedEmblemId':
            (saveData['equippedEmblemId'] as String?) ?? 'emb_none',
        'hasFlagTerritoryPack':
            (saveData['hasFlagTerritoryPack'] as bool?) ?? false,
        'equippedDefenseSystemId':
            (saveData['equippedDefenseSystemId'] as String?) ?? 'def_border_wall',
        'equippedDefenseLevel':
            (saveData['equippedDefenseLevel'] as num?)?.toInt() ?? 1,
        'equippedShipSkinId':
            (saveData['equippedShipSkinId'] as String?) ?? 'ship_classic',
        'equippedShipLevel':
            (saveData['equippedShipLevel'] as num?)?.toInt() ?? 1,
        'equippedAirstrikeSkinId':
            (saveData['equippedAirstrikeSkinId'] as String?) ?? 'air_classic',
        'equippedAirstrikeLevel':
            (saveData['equippedAirstrikeLevel'] as num?)?.toInt() ?? 1,
        'equippedMissileSkinId':
            (saveData['equippedMissileSkinId'] as String?) ?? 'missile_classic',
        'equippedMissileLevel':
            (saveData['equippedMissileLevel'] as num?)?.toInt() ?? 1,
        'vipLevel': (saveData['vipLevel'] as num?)?.toInt() ?? 0,
        'equippedGlobeSkinId':
            (saveData['equippedGlobeSkinId'] as String?) ?? 'globe_classic',
        'equippedAvatarFrameId':
            (saveData['equippedAvatarFrameId'] as String?) ?? 'frame_none',
        'equippedChatBubbleId':
            (saveData['equippedChatBubbleId'] as String?) ?? 'bubble_classic',
        'unlockedAchievements': (saveData['unlockedAchievements'] is List)
            ? (saveData['unlockedAchievements'] as List)
                .map((e) => e.toString())
                .toList()
            : const <String>[],
        'rankPoints': (saveData['rankPoints'] as num?)?.toInt() ?? 0,
        'winStreak': (saveData['winStreak'] as num?)?.toInt() ?? 0,
        'wins': (saveData['wins'] as num?)?.toInt() ?? 0,
        'matches': (saveData['matches'] as num?)?.toInt() ?? 0,
        'stars': (saveData['totalStars'] as num?)?.toInt() ?? 0,
        'stagesCleared': (saveData['stagesCleared'] as num?)?.toInt() ?? 0,
        'conqueredStages': (saveData['conqueredStages'] is List)
            ? (saveData['conqueredStages'] as List)
                .map((e) => (e as num).toInt())
                .toList()
            : const <int>[],
      };
      _saveStore();
      return _sendJson(req, {'ok': true, 'updatedAt': nowIso});
    }

    if (path == '/api/cloud/restore' && req.method == 'GET') {
      final accountId = (req.uri.queryParameters['accountId'] ?? '').trim();
      final record = _cloudSaves[accountId];
      if (record == null) {
        return _sendJson(req, {'ok': false, 'error': 'not_found'}, status: 404);
      }
      return _sendJson(req, {'ok': true, 'record': record});
    }

    // --- NATIVE SIGN IN WITH APPLE & GOOGLE CLOUD ACCOUNT LOGIN ---
    if (path == '/api/cloud/auth_login' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final provider = ((body['provider'] as String?) ?? '').trim().toLowerCase();
      final providerUserId = ((body['providerUserId'] as String?) ?? '').trim();
      final currentAccountId = ((body['currentAccountId'] as String?) ?? '').trim();
      final displayName = ((body['displayName'] as String?) ?? '').trim();
      final email = ((body['email'] as String?) ?? '').trim();
      final incomingSave = body['save'] as Map<String, dynamic>?;

      if ((provider != 'apple' && provider != 'google') || providerUserId.isEmpty) {
        return _sendJson(req, {'ok': false, 'error': 'invalid_auth'}, status: 400);
      }

      final identityKey = '$provider:$providerUserId';
      final existingAccountId = _authIdentityIndex[identityKey];
      final nowIso = DateTime.now().toUtc().toIso8601String();

      if (existingAccountId != null && existingAccountId.isNotEmpty) {
        final rec = _cloudSaves[existingAccountId];
        return _sendJson(req, {
          'ok': true,
          'isNew': false,
          'accountId': existingAccountId,
          'provider': provider,
          'record': rec,
        });
      }

      // Bind new Apple/Google identity to current accountId (or mint fresh EF-XXXXXX)
      String assignedId = currentAccountId;
      if (assignedId.isEmpty || _authIdentityIndex.values.contains(assignedId)) {
        const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
        final rnd = math.Random.secure();
        final suffix = List.generate(6, (_) => chars[rnd.nextInt(chars.length)]).join();
        assignedId = 'EF-$suffix';
      }
      _authIdentityIndex[identityKey] = assignedId;
      if (incomingSave != null) {
        _cloudSaves[assignedId] = {
          'accountId': assignedId,
          'provider': provider,
          'providerUserId': providerUserId,
          'email': email,
          'displayName': displayName,
          'updatedAt': nowIso,
          'save': incomingSave,
        };
      }
      _saveStore();
      return _sendJson(req, {
        'ok': true,
        'isNew': true,
        'accountId': assignedId,
        'provider': provider,
        'record': _cloudSaves[assignedId],
      });
    }

    // --- PERMANENT ACCOUNT DELETION (Apple App Review Guideline 5.1.1(v)) ---
    if (path == '/api/cloud/delete' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final accountId = ((body['accountId'] as String?) ?? '').trim();
      final provider = ((body['provider'] as String?) ?? '').trim().toLowerCase();
      final providerUserId = ((body['providerUserId'] as String?) ?? '').trim();
      if (accountId.isEmpty) {
        return _sendJson(req, {'ok': false, 'error': 'missing_accountId'}, status: 400);
      }
      _cloudSaves.remove(accountId);
      _profiles.remove(accountId);
      _friends.remove(accountId);
      _incomingRequests.remove(accountId);
      _gemGifts.remove(accountId);
      _tournamentScores.remove(accountId);
      for (final fSet in _friends.values) {
        fSet.remove(accountId);
      }
      _authIdentityIndex.removeWhere((k, v) =>
          v == accountId ||
          (provider.isNotEmpty &&
              providerUserId.isNotEmpty &&
              k == '$provider:$providerUserId'));
      _saveStore();
      return _sendJson(req, {'ok': true, 'deleted': true});
    }

    // --- UGC CONTENT & USER MODERATION REPORTS (Apple Guideline 1.2) ---
    if (path == '/api/moderation/report' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final targetAccountId = ((body['targetAccountId'] as String?) ?? '').trim();
      final reporterId = ((body['reporterId'] as String?) ?? '').trim();
      final reason = ((body['reason'] as String?) ?? 'inappropriate').trim();
      final contentType = ((body['contentType'] as String?) ?? 'chat').trim();
      final contentSnippet = ((body['contentSnippet'] as String?) ?? '').trim();
      stderr.writeln(
        '[MODERATION REPORT] by=$reporterId target=$targetAccountId '
        'type=$contentType reason=$reason snippet="${contentSnippet.length > 120 ? contentSnippet.substring(0, 120) : contentSnippet}"',
      );
      return _sendJson(req, {
        'ok': true,
        'reported': true,
        'receivedAt': DateTime.now().toUtc().toIso8601String(),
      });
    }

    // --- GLOBAL & COUNTRY FULL LEADERBOARD API (#1 to End + Exact Player Rank!) ---
    if (path == '/api/leaderboard' && req.method == 'GET') {
      final flagFilter = (req.uri.queryParameters['flagId'] ?? '').trim();
      final accountId = (req.uri.queryParameters['accountId'] ?? '').trim();
      final list = _profiles.values.where((p) {
        if (flagFilter.isEmpty || flagFilter == 'all') return true;
        return p['flagId'] == flagFilter;
      }).toList()
        ..sort((a, b) {
          final tCmp = ((b['rankPoints'] as num?)?.toInt() ?? 0)
              .compareTo((a['rankPoints'] as num?)?.toInt() ?? 0);
          if (tCmp != 0) return tCmp;
          final wCmp = ((b['wins'] as num?)?.toInt() ?? 0)
              .compareTo((a['wins'] as num?)?.toInt() ?? 0);
          if (wCmp != 0) return wCmp;
          return ((b['stars'] as num?)?.toInt() ?? 0)
              .compareTo((a['stars'] as num?)?.toInt() ?? 0);
        });

      int myRank = -1;
      Map<String, dynamic>? myEntry;
      if (accountId.isNotEmpty) {
        for (int i = 0; i < list.length; i++) {
          if (list[i]['accountId'] == accountId) {
            myRank = i + 1;
            myEntry = list[i];
            break;
          }
        }
      }
      return _sendJson(req, {
        'ok': true,
        'totalPlayers': list.length,
        'myRank': myRank,
        'myEntry': myEntry,
        'entries': list.take(500).toList(),
      });
    }

    // --- CLANS API ---
    if (path == '/api/clans' && req.method == 'GET') {
      final list = _clans.values.toList()
        ..sort((a, b) =>
            ((b['totalPoints'] as num?)?.toInt() ?? 0)
                .compareTo((a['totalPoints'] as num?)?.toInt() ?? 0));
      return _sendJson(req, {'ok': true, 'clans': list});
    }

    if (path == '/api/clans/create' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final name = ((body['name'] as String?) ?? '').trim();
      final tag = ((body['tag'] as String?) ?? '').trim().toUpperCase();
      if (name.length < 2 || tag.length < 2 || tag.length > 4) {
        return _sendJson(req, {'ok': false, 'error': 'invalid_clan'}, status: 400);
      }
      final id = 'clan_${DateTime.now().millisecondsSinceEpoch}';
      final clan = {
        'id': id,
        'tag': tag,
        'name': name,
        'flagId': (body['flagId'] as String?) ?? 'krd',
        'colorHex': (body['colorHex'] as num?)?.toInt() ?? 0xFFFFD60A,
        'membersCount': 1,
        'totalPoints': (body['rankPoints'] as num?)?.toInt() ?? 100,
      };
      _clans[id] = clan;
      _saveStore();
      return _sendJson(req, {'ok': true, 'clan': clan});
    }

    if (path == '/api/clans/join' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final clanId = (body['clanId'] as String?) ?? '';
      final clan = _clans[clanId];
      if (clan == null) {
        return _sendJson(req, {'ok': false, 'error': 'not_found'}, status: 404);
      }
      clan['membersCount'] = ((clan['membersCount'] as num?)?.toInt() ?? 1) + 1;
      clan['totalPoints'] = ((clan['totalPoints'] as num?)?.toInt() ?? 0) +
          ((body['rankPoints'] as num?)?.toInt() ?? 0);
      _saveStore();
      return _sendJson(req, {'ok': true, 'clan': clan});
    }

    // --- CLAN WARS API (Clan vs Clan Battle Results & Live War Log) ---
    if (path == '/api/clans/wars' && req.method == 'GET') {
      return _sendJson(req, {'ok': true, 'wars': _clanWarLog.take(25).toList()});
    }

    if (path == '/api/clans/war_result' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final attackerId = ((body['attackerClanId'] as String?) ?? '').trim();
      final defenderId = ((body['defenderClanId'] as String?) ?? '').trim();
      final attackerTag = ((body['attackerClanTag'] as String?) ?? 'SOLO').trim();
      final defenderTag = ((body['defenderClanTag'] as String?) ?? 'CLN').trim();
      final playerName = ((body['playerName'] as String?) ?? 'Commander').trim();
      final won = (body['won'] as bool?) ?? false;
      final warPoints = (body['warPoints'] as num?)?.toInt() ?? 250;

      if (won) {
        final atk = _clans[attackerId];
        if (atk != null) {
          atk['totalPoints'] = ((atk['totalPoints'] as num?)?.toInt() ?? 0) + warPoints;
        }
        final def = _clans[defenderId];
        if (def != null) {
          final cur = (def['totalPoints'] as num?)?.toInt() ?? 0;
          def['totalPoints'] = math.max(0, cur - (warPoints ~/ 3));
        }
      }

      final entry = {
        'id': 'war_${DateTime.now().microsecondsSinceEpoch}',
        'attackerClanTag': attackerTag,
        'defenderClanTag': defenderTag,
        'playerName': playerName,
        'won': won,
        'warPoints': won ? warPoints : 0,
        'playedAt': DateTime.now().toUtc().toIso8601String(),
      };
      _clanWarLog.insert(0, entry);
      if (_clanWarLog.length > 40) _clanWarLog.removeLast();
      _saveStore();
      return _sendJson(req, {'ok': true, 'entry': entry});
    }

    // --- GLOBAL & NATIVE-LANGUAGE WORLD CHAT API ---
    const validChannels = {'global', 'kurdish', 'persian', 'turkish', 'arabic'};
    if (path == '/api/global_chat/messages' && req.method == 'GET') {
      final ch = (req.uri.queryParameters['channel'] ?? 'global').trim();
      final channel = validChannels.contains(ch) ? ch : 'global';
      _seedGlobalChatsIfEmpty();
      final msgs = _globalChats[channel] ?? const [];
      return _sendJson(req, {'ok': true, 'channel': channel, 'messages': msgs});
    }

    if (path == '/api/global_chat/send' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final rawCh = ((body['channel'] as String?) ?? 'global').trim();
      final channel = validChannels.contains(rawCh) ? rawCh : 'global';
      final fromId = ((body['fromId'] as String?) ?? '').trim();
      final text = ((body['text'] as String?) ?? '').trim();
      if (fromId.isEmpty || text.isEmpty || text.length > 360) {
        return _sendJson(req, {'ok': false, 'error': 'invalid_message'}, status: 400);
      }
      final prof = _profiles[fromId];
      final rawAvatar = ((body['senderCustomAvatarBase64'] as String?) ??
          (prof?['customAvatarBase64'] as String?) ??
          '');
      final msg = {
        'id': 'gc_${DateTime.now().microsecondsSinceEpoch}',
        'channel': channel,
        'fromId': fromId,
        'senderName': ((body['senderName'] as String?) ??
            (prof?['name'] as String?) ??
            'Commander'),
        'senderClanTag': ((body['senderClanTag'] as String?) ??
            (prof?['clanTag'] as String?) ??
            ''),
        'senderFlagId': ((body['senderFlagId'] as String?) ??
            (prof?['flagId'] as String?) ??
            'krd'),
        'senderAvatarId': ((body['senderAvatarId'] as String?) ??
            (prof?['avatarId'] as String?) ??
            'av_commander'),
        'senderCustomAvatarBase64': rawAvatar.length <= 220000 ? rawAvatar : '',
        'senderRankPoints': (body['senderRankPoints'] as num?)?.toInt() ??
            (prof?['rankPoints'] as num?)?.toInt() ??
            0,
        'senderWinStreak': (body['senderWinStreak'] as num?)?.toInt() ??
            (prof?['winStreak'] as num?)?.toInt() ??
            0,
        'senderVipLevel': (body['senderVipLevel'] as num?)?.toInt() ??
            (prof?['vipLevel'] as num?)?.toInt() ??
            0,
        'senderAvatarFrameId': (body['senderAvatarFrameId'] as String?) ??
            (prof?['equippedAvatarFrameId'] as String?) ??
            'frame_none',
        'senderChatBubbleId': (body['senderChatBubbleId'] as String?) ??
            (prof?['equippedChatBubbleId'] as String?) ??
            'bubble_classic',
        'kind': ((body['kind'] as String?) ?? 'text'),
        'text': text,
        'sentAt': DateTime.now().toUtc().toIso8601String(),
      };
      final list = _globalChats.putIfAbsent(channel, () => <Map<String, dynamic>>[]);
      list.add(msg);
      if (list.length > 100) list.removeRange(0, list.length - 100);
      _saveStore();
      return _sendJson(req, {'ok': true, 'message': msg});
    }

    if (path == '/api/global_chat/react' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final rawCh = ((body['channel'] as String?) ?? 'global').trim();
      final channel = validChannels.contains(rawCh) ? rawCh : 'global';
      final msgId = ((body['messageId'] as String?) ?? '').trim();
      final emoji = ((body['emoji'] as String?) ?? '').trim();
      const allowedEmojis = {'🔥', '👏', '😂', '⚔️', '❤️'};
      if (msgId.isEmpty || !allowedEmojis.contains(emoji)) {
        return _sendJson(req, {'ok': false, 'error': 'invalid_reaction'}, status: 400);
      }
      final list = _globalChats[channel] ?? const <Map<String, dynamic>>[];
      for (final m in list) {
        if (m['id'] == msgId) {
          final rx = (m['reactions'] as Map?)?.map(
                (k, v) => MapEntry(k.toString(), (v as num?)?.toInt() ?? 0),
              ) ??
              <String, int>{};
          rx[emoji] = (rx[emoji] ?? 0) + 1;
          m['reactions'] = rx;
          _saveStore();
          return _sendJson(req, {'ok': true, 'reactions': rx});
        }
      }
      return _sendJson(req, {'ok': false, 'error': 'not_found'}, status: 404);
    }

    // --- WEEKLY CLAN WARS SEASON API ---
    if (path == '/api/clans/season' && req.method == 'GET') {
      _ensureCurrentClanSeasonWeek();
      final standings = _clanSeasonScores.values.toList()
        ..sort((a, b) => ((b['weeklyPoints'] as num?)?.toInt() ?? 0)
            .compareTo((a['weeklyPoints'] as num?)?.toInt() ?? 0));
      return _sendJson(req, {
        'ok': true,
        'weekNumber': _clanSeasonWeek,
        'standings': standings.take(30).toList(),
      });
    }

    if (path == '/api/clans/season/contribute' && req.method == 'POST') {
      _ensureCurrentClanSeasonWeek();
      final body = await _readJsonBody(req);
      final clanId = ((body['clanId'] as String?) ?? '').trim();
      final delta = ((body['points'] as num?)?.toInt() ?? 0).clamp(0, 500);
      if (clanId.isEmpty || delta <= 0) {
        return _sendJson(req, {'ok': false, 'error': 'invalid_clan'}, status: 400);
      }
      final clan = _clans[clanId];
      final existing = _clanSeasonScores.putIfAbsent(clanId, () => {
        'clanId': clanId,
        'tag': clan?['tag'] ?? ((body['clanTag'] as String?) ?? 'CLN'),
        'name': clan?['name'] ?? ((body['clanName'] as String?) ?? 'Clan'),
        'flagId': clan?['flagId'] ?? ((body['flagId'] as String?) ?? 'krd'),
        'colorHex': clan?['colorHex'] ?? 0xFFFFD60A,
        'weeklyPoints': 0,
        'warsWon': 0,
      });
      existing['weeklyPoints'] =
          ((existing['weeklyPoints'] as num?)?.toInt() ?? 0) + delta;
      existing['warsWon'] =
          ((existing['warsWon'] as num?)?.toInt() ?? 0) + 1;
      if (clan != null) {
        clan['totalPoints'] = ((clan['totalPoints'] as num?)?.toInt() ?? 0) + delta;
      }
      _saveStore();
      return _sendJson(req, {'ok': true, 'weekNumber': _clanSeasonWeek, 'entry': existing});
    }

    // --- CLAN CHAT & WAR RALLY API ---
    if (path == '/api/clan_chat/messages' && req.method == 'GET') {
      final clanId = (req.uri.queryParameters['clanId'] ?? '').trim();
      final msgs = _clanChats[clanId] ?? const [];
      return _sendJson(req, {'ok': true, 'messages': msgs});
    }

    if (path == '/api/clan_chat/send' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final clanId = ((body['clanId'] as String?) ?? '').trim();
      final fromId = ((body['fromId'] as String?) ?? '').trim();
      if (clanId.isEmpty || fromId.isEmpty) {
        return _sendJson(req, {'ok': false, 'error': 'invalid_clan'}, status: 400);
      }
      final audioBase64 = (body['audioBase64'] as String?) ?? '';
      if (audioBase64.length > 2 * 1024 * 1024) {
        return _sendJson(req, {'ok': false, 'error': 'voice_too_large'}, status: 413);
      }
      final msg = {
        'id': 'cm_${DateTime.now().microsecondsSinceEpoch}',
        'clanId': clanId,
        'fromId': fromId,
        'senderName': (body['senderName'] as String?) ?? 'Commander',
        'senderFlagId': (body['senderFlagId'] as String?) ?? 'krd',
        'kind': (body['kind'] as String?) ?? 'text',
        'text': (body['text'] as String?) ?? '',
        'audioBase64': audioBase64,
        'durationMs': (body['durationMs'] as num?)?.toInt() ?? 0,
        'rallyTargetClanId': (body['rallyTargetClanId'] as String?) ?? '',
        'rallyTargetClanTag': (body['rallyTargetClanTag'] as String?) ?? '',
        'rallyTargetClanName': (body['rallyTargetClanName'] as String?) ?? '',
        'sentAt': DateTime.now().toUtc().toIso8601String(),
      };
      final list = _clanChats.putIfAbsent(clanId, () => <Map<String, dynamic>>[]);
      list.add(msg);
      if (list.length > 120) list.removeRange(0, list.length - 120);
      _saveStore();
      return _sendJson(req, {'ok': true, 'message': msg});
    }

    if (path == '/api/clan_chat/react' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final clanId = ((body['clanId'] as String?) ?? '').trim();
      final msgId = ((body['messageId'] as String?) ?? '').trim();
      final emoji = ((body['emoji'] as String?) ?? '').trim();
      const allowedEmojis = {'🔥', '👏', '😂', '⚔️', '❤️'};
      if (clanId.isEmpty || msgId.isEmpty || !allowedEmojis.contains(emoji)) {
        return _sendJson(req, {'ok': false, 'error': 'invalid_reaction'}, status: 400);
      }
      final list = _clanChats[clanId] ?? const <Map<String, dynamic>>[];
      for (final m in list) {
        if (m['id'] == msgId) {
          final rx = (m['reactions'] as Map?)?.map(
                (k, v) => MapEntry(k.toString(), (v as num?)?.toInt() ?? 0),
              ) ??
              <String, int>{};
          rx[emoji] = (rx[emoji] ?? 0) + 1;
          m['reactions'] = rx;
          _saveStore();
          return _sendJson(req, {'ok': true, 'reactions': rx});
        }
      }
      return _sendJson(req, {'ok': false, 'error': 'not_found'}, status: 404);
    }

    // --- WEEKLY TOURNAMENT API ---
    if (path == '/api/tournament/standings' && req.method == 'GET') {
      final list = _tournamentScores.values.toList()
        ..sort((a, b) =>
            ((b['trophies'] as num?)?.toInt() ?? 0)
                .compareTo((a['trophies'] as num?)?.toInt() ?? 0));
      return _sendJson(req, {'ok': true, 'standings': list.take(100).toList()});
    }

    if (path == '/api/tournament/report' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final accountId = ((body['accountId'] as String?) ?? '').trim();
      if (accountId.isEmpty) {
        return _sendJson(req, {'ok': false, 'error': 'missing_id'}, status: 400);
      }
      final prev = _tournamentScores[accountId];
      final added = (body['trophiesEarned'] as num?)?.toInt() ?? 0;
      final won = (body['won'] as bool?) ?? false;
      final next = {
        'accountId': accountId,
        'name': (body['name'] as String?) ?? 'Commander',
        'clanTag': (body['clanTag'] as String?) ?? '',
        'flagId': (body['flagId'] as String?) ?? 'krd',
        'trophies': ((prev?['trophies'] as num?)?.toInt() ?? 0) + added,
        'wins': ((prev?['wins'] as num?)?.toInt() ?? 0) + (won ? 1 : 0),
      };
      _tournamentScores[accountId] = next;
      _saveStore();
      return _sendJson(req, {'ok': true, 'entry': next});
    }

    // --- FRIENDS & FRIEND REQUESTS API ---
    if (path == '/api/friends/state' && req.method == 'GET') {
      final accountId = (req.uri.queryParameters['accountId'] ?? '').trim();
      final query = (req.uri.queryParameters['q'] ?? '').trim().toLowerCase();
      final myFriendIds = _friends[accountId] ?? const <String>{};
      final myIncomingIds = _incomingRequests[accountId] ?? const <String>{};
      final myOutgoingIds = <String>[];
      _incomingRequests.forEach((targetId, reqs) {
        if (reqs.contains(accountId)) myOutgoingIds.add(targetId);
      });

      Map<String, dynamic> profileOrStub(String id) {
        return _profiles[id] ??
            {
              'accountId': id,
              'name': id,
              'clanTag': '',
              'flagId': 'krd',
              'avatarId': 'av_commander',
              'rankPoints': 120,
              'wins': 0,
              'stars': 0,
            };
      }

      final friendsList = myFriendIds.map(profileOrStub).toList();
      final incomingList = myIncomingIds.map(profileOrStub).toList();
      final discoverList = _profiles.values.where((p) {
        final pid = (p['accountId'] as String?) ?? '';
        if (pid.isEmpty || pid == accountId || myFriendIds.contains(pid)) {
          return false;
        }
        if (query.isEmpty) return true;
        final name = ((p['name'] as String?) ?? '').toLowerCase();
        return name.contains(query) || pid.toLowerCase().contains(query);
      }).take(25).toList();

      return _sendJson(req, {
        'ok': true,
        'friends': friendsList,
        'incomingRequests': incomingList,
        'outgoingRequests': myOutgoingIds,
        'discover': discoverList,
      });
    }

    if (path == '/api/friends/request' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final fromId = ((body['fromId'] as String?) ?? '').trim();
      final toId = ((body['toId'] as String?) ?? '').trim();
      if (fromId.isEmpty || toId.isEmpty || fromId == toId) {
        return _sendJson(req, {'ok': false, 'error': 'invalid_ids'}, status: 400);
      }
      if (_friends[fromId]?.contains(toId) == true) {
        return _sendJson(req, {'ok': true, 'status': 'already_friends'});
      }
      // Showcase seed commanders auto-accept so solo users can immediately test chat/voice/emoji!
      if (toId.startsWith('seed_')) {
        _friends.putIfAbsent(fromId, () => <String>{}).add(toId);
        _friends.putIfAbsent(toId, () => <String>{}).add(fromId);
        _saveStore();
        return _sendJson(req, {'ok': true, 'status': 'accepted'});
      }
      // If the other player already sent us a request, accept mutually!
      if (_incomingRequests[fromId]?.contains(toId) == true) {
        _incomingRequests[fromId]?.remove(toId);
        _friends.putIfAbsent(fromId, () => <String>{}).add(toId);
        _friends.putIfAbsent(toId, () => <String>{}).add(fromId);
        _saveStore();
        return _sendJson(req, {'ok': true, 'status': 'accepted'});
      }
      _incomingRequests.putIfAbsent(toId, () => <String>{}).add(fromId);
      _saveStore();
      return _sendJson(req, {'ok': true, 'status': 'requested'});
    }

    if (path == '/api/friends/respond' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final accountId = ((body['accountId'] as String?) ?? '').trim();
      final requesterId = ((body['requesterId'] as String?) ?? '').trim();
      final accept = (body['accept'] as bool?) ?? false;
      _incomingRequests[accountId]?.remove(requesterId);
      if (accept && accountId.isNotEmpty && requesterId.isNotEmpty) {
        _friends.putIfAbsent(accountId, () => <String>{}).add(requesterId);
        _friends.putIfAbsent(requesterId, () => <String>{}).add(accountId);
      }
      _saveStore();
      return _sendJson(req, {'ok': true, 'accepted': accept});
    }

    if (path == '/api/friends/remove' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final accountId = ((body['accountId'] as String?) ?? '').trim();
      final friendId = ((body['friendId'] as String?) ?? '').trim();
      _friends[accountId]?.remove(friendId);
      _friends[friendId]?.remove(accountId);
      _saveStore();
      return _sendJson(req, {'ok': true});
    }

    // --- DIRECT FRIEND CHAT API (TEXT + VOICE NOTES + EMOJI/STICKERS) ---
    String chatPairKey(String a, String b) {
      final pair = [a.trim(), b.trim()]..sort();
      return '${pair[0]}__${pair[1]}';
    }

    if (path == '/api/chat/messages' && req.method == 'GET') {
      final a = (req.uri.queryParameters['a'] ?? '').trim();
      final b = (req.uri.queryParameters['b'] ?? '').trim();
      final key = chatPairKey(a, b);
      final msgs = _chats[key] ?? const [];
      return _sendJson(req, {'ok': true, 'messages': msgs});
    }

    if (path == '/api/chat/send' && req.method == 'POST') {
      final body = await _readJsonBody(req);
      final fromId = ((body['fromId'] as String?) ?? '').trim();
      final toId = ((body['toId'] as String?) ?? '').trim();
      final kind = (body['kind'] as String?) ?? 'text'; // 'text' | 'voice' | 'emoji'
      final text = (body['text'] as String?) ?? '';
      final audioBase64 = (body['audioBase64'] as String?) ?? '';
      final durationMs = (body['durationMs'] as num?)?.toInt() ?? 0;

      if (fromId.isEmpty || toId.isEmpty) {
        return _sendJson(req, {'ok': false, 'error': 'invalid_ids'}, status: 400);
      }
      if (audioBase64.length > 2 * 1024 * 1024) {
        return _sendJson(req, {'ok': false, 'error': 'voice_too_large'}, status: 413);
      }

      final msg = {
        'id': 'm_${DateTime.now().microsecondsSinceEpoch}',
        'fromId': fromId,
        'toId': toId,
        'kind': kind,
        'text': text,
        'audioBase64': audioBase64,
        'durationMs': durationMs,
        'sentAt': DateTime.now().toUtc().toIso8601String(),
      };
      final key = chatPairKey(fromId, toId);
      final list = _chats.putIfAbsent(key, () => <Map<String, dynamic>>[]);
      list.add(msg);
      if (list.length > 120) {
        list.removeRange(0, list.length - 120);
      }
      _saveStore();
      return _sendJson(req, {'ok': true, 'message': msg});
    }

    // --- REAL-TIME WEBSOCKET ENDPOINT ---
    if (path == '/ws' && WebSocketTransformer.isUpgradeRequest(req)) {
      final ws = await WebSocketTransformer.upgrade(req);
      final clientId = 'p_${_nextClientSeq++}';
      final client = _ConnectedClient(clientId, ws);
      _clients[clientId] = client;

      ws.listen(
        (raw) => _onMessage(client, raw),
        onDone: () => _onDisconnect(client),
        onError: (_) => _onDisconnect(client),
      );
      return;
    }

    req.response
      ..statusCode = HttpStatus.notFound
      ..write('Empire Front Server. Connect WebSocket at /ws');
    await req.response.close();
  }

  Future<Map<String, dynamic>> _readJsonBody(HttpRequest req) async {
    try {
      final raw = await utf8.decoder.bind(req).join();
      if (raw.isEmpty) return {};
      return jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return {};
    }
  }

  Future<void> _sendJson(HttpRequest req, Map<String, dynamic> data, {int status = 200}) async {
    req.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(data));
    await req.response.close();
  }

  String _generateUniqueRoomCode() {
    for (int attempt = 0; attempt < 50; attempt++) {
      final buf = StringBuffer();
      for (int i = 0; i < 6; i++) {
        buf.write(_kRoomCodeChars[_codeRng.nextInt(_kRoomCodeChars.length)]);
      }
      final code = buf.toString();
      if (!_privateRoomsByCode.containsKey(code)) return code;
    }
    return 'EF${1000 + _codeRng.nextInt(8999)}';
  }

  void _populateClientProfile(_ConnectedClient client, Map<String, dynamic> data) {
    client.playerName = ((data['playerName'] as String?) ?? 'Commander').trim();
    if (client.playerName.isEmpty) client.playerName = 'Commander';
    client.preferredFlagId = (data['flagId'] as String?) ?? 'usa';
    client.assignedFlagId = client.preferredFlagId;
    client.hasFlagPack = (data['hasFlagPack'] as bool?) ?? false;
    client.commanderRank = (data['commanderRank'] as num?)?.toInt() ?? 1;
    client.colorHex = (data['colorHex'] as num?)?.toInt() ?? 0xFF00B8FF;
    client.emblem = (data['emblem'] as String?) ?? '';
    client.avatarId = (data['avatarId'] as String?) ?? 'av_commander';
    client.avatarFrameId = (data['avatarFrameId'] as String?) ?? 'frame_none';
    client.micMode = 'off';
    client.isSpeaking = false;
  }

  void _onMessage(_ConnectedClient client, dynamic raw) {
    if (raw is! String) return;
    Map<String, dynamic> data;
    try {
      data = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }

    final type = data['type'] as String? ?? '';
    switch (type) {
      case 'join_queue':
        _handleJoinQueue(client, data);
        break;
      case 'create_private_room':
        _handleCreatePrivateRoom(client, data);
        break;
      case 'join_private_room':
        _handleJoinPrivateRoom(client, data);
        break;
      case 'start_now':
        _handleStartNow(client);
        break;
      case 'pick_conflict_flag':
        _handlePickConflictFlag(client, data);
        break;
      case 'leave_queue':
        _leaveCurrentRoom(client);
        break;
      case 'game_action':
        _handleGameAction(client, data);
        break;
      case 'voice_state':
        _handleVoiceState(client, data);
        break;
      case 'rtc_signal':
        _handleRtcSignal(client, data);
        break;
      case 'ping':
        client.send({'type': 'pong', 'ts': data['ts']});
        break;
    }
  }

  void _handleCreatePrivateRoom(_ConnectedClient client, Map<String, dynamic> data) {
    _leaveCurrentRoom(client);
    _populateClientProfile(client, data);

    final stageNumber = (data['stageNumber'] as num?)?.toInt() ?? 0;
    final mapId = (data['mapId'] as String?) ?? 'country_italy';
    final teamMode = (data['teamMode'] as String?) ?? 'ffa';
    final totalArmies = teamMode == '2v2_allies'
        ? 4
        : (teamMode == '1v1_duel'
            ? 2
            : ((data['totalArmies'] as num?)?.toInt() ?? 6).clamp(2, 12));

    final roomId = 'priv_${_nextRoomSeq++}';
    final code = _generateUniqueRoomCode();
    final room = _GameRoom(
      roomId: roomId,
      roomCode: code,
      hostClientId: client.clientId,
      stageNumber: stageNumber,
      mapId: mapId,
      teamMode: teamMode,
      maxPlayers: totalArmies,
    );
    room.countdownSec = 0; // Private rooms wait for Host to press Start!
    _rooms[roomId] = room;
    _privateRoomsByCode[code] = room;

    client.roomId = roomId;
    room.humans.add(client);

    client.send({
      'type': 'queue_joined',
      'roomId': room.roomId,
      'roomCode': code,
      'isPrivate': true,
      'isHost': true,
      'myClientId': client.clientId,
      'stageNumber': room.stageNumber,
      'mapId': room.mapId,
      'teamMode': room.teamMode,
      'countdownSec': 0,
      'maxPlayers': room.maxPlayers,
      'players': room.lobbyPlayersJson(),
    });
  }

  void _handleJoinPrivateRoom(_ConnectedClient client, Map<String, dynamic> data) {
    _leaveCurrentRoom(client);
    _populateClientProfile(client, data);

    final code = ((data['roomCode'] as String?) ?? '').trim().toUpperCase();
    final room = _privateRoomsByCode[code];
    if (room == null || room.started) {
      client.send({
        'type': 'room_error',
        'code': 'room_not_found',
      });
      return;
    }
    if (room.humans.length >= room.maxPlayers) {
      client.send({
        'type': 'room_error',
        'code': 'room_full',
      });
      return;
    }

    client.roomId = room.roomId;
    room.humans.add(client);
    _resolveRoomFlagsInLobby(room);

    client.send({
      'type': 'queue_joined',
      'roomId': room.roomId,
      'roomCode': room.roomCode,
      'isPrivate': true,
      'isHost': client.clientId == room.hostClientId,
      'myClientId': client.clientId,
      'stageNumber': room.stageNumber,
      'mapId': room.mapId,
      'teamMode': room.teamMode,
      'countdownSec': 0,
      'maxPlayers': room.maxPlayers,
      'players': room.lobbyPlayersJson(),
    });

    room.broadcast(
      {
        'type': 'lobby_update',
        'roomId': room.roomId,
        'roomCode': room.roomCode,
        'isPrivate': true,
        'countdownSec': 0,
        'maxPlayers': room.maxPlayers,
        'players': room.lobbyPlayersJson(),
      },
      exceptClientId: client.clientId,
    );
  }

  void _handleJoinQueue(_ConnectedClient client, Map<String, dynamic> data) {
    _leaveCurrentRoom(client);
    _populateClientProfile(client, data);

    final stageNumber = (data['stageNumber'] as num?)?.toInt() ?? 0;
    final mapId = (data['mapId'] as String?) ?? 'country_italy';
    final totalArmies = ((data['totalArmies'] as num?)?.toInt() ?? 6).clamp(2, 12);
    client.queuedStageNumber = stageNumber;

    // 3-Stage Smart Expanding Matchmaking:
    // Priority 1: Exact same stage & map
    // Priority 2: Room already in Phase 2 (nearby stages ±35) — closest stage gap!
    // Priority 3: Room already in Phase 3 (global cross-stage) — closest stage gap!
    _GameRoom? room;
    for (final r in _rooms.values) {
      if (!r.isPrivate &&
          !r.started &&
          r.stageNumber == stageNumber &&
          r.mapId == mapId &&
          r.humans.length < r.maxPlayers) {
        room = r;
        break;
      }
    }

    if (room == null) {
      int bestGap = 999999;
      for (final r in _rooms.values) {
        if (r.isPrivate || r.started || r.humans.length >= r.maxPlayers) continue;
        final gap = (r.stageNumber - stageNumber).abs();
        final allowed = (r.matchPhase >= 2 && gap <= 35) || r.matchPhase >= 3;
        if (allowed && gap < bestGap) {
          bestGap = gap;
          room = r;
        }
      }
    }

    if (room == null) {
      final roomId = 'room_${_nextRoomSeq++}';
      room = _GameRoom(
        roomId: roomId,
        hostClientId: client.clientId,
        stageNumber: stageNumber,
        mapId: mapId,
        maxPlayers: totalArmies,
      );
      _rooms[roomId] = room;
      _startLobbyCountdown(room);
    }

    client.roomId = room.roomId;
    room.humans.add(client);
    _resolveRoomFlagsInLobby(room);

    client.send({
      'type': 'queue_joined',
      'roomId': room.roomId,
      'isPrivate': false,
      'isHost': client.clientId == room.hostClientId,
      'myClientId': client.clientId,
      'stageNumber': room.stageNumber,
      'mapId': room.mapId,
      'matchPhase': room.matchPhaseName,
      'countdownSec': room.countdownSec,
      'maxPlayers': room.maxPlayers,
      'players': room.lobbyPlayersJson(),
    });

    room.broadcast(
      {
        'type': 'lobby_update',
        'roomId': room.roomId,
        'isPrivate': false,
        'stageNumber': room.stageNumber,
        'mapId': room.mapId,
        'matchPhase': room.matchPhaseName,
        'countdownSec': room.countdownSec,
        'maxPlayers': room.maxPlayers,
        'players': room.lobbyPlayersJson(),
      },
      exceptClientId: client.clientId,
    );

    if (room.humans.length >= room.maxPlayers) {
      _startMatch(room);
    }
  }

  /// Enforces Rank-Priority Country Flag ownership among human players in the lobby!
  void _resolveRoomFlagsInLobby(_GameRoom room) {
    final flagOwners = room.humans.where((h) => h.hasFlagPack).toList()
      ..sort((a, b) => b.commanderRank.compareTo(a.commanderRank));

    final used = <String>{};
    final conflicted = <_ConnectedClient>[];

    for (final h in flagOwners) {
      if (!used.contains(h.preferredFlagId)) {
        h.assignedFlagId = h.preferredFlagId;
        used.add(h.preferredFlagId);
      } else {
        conflicted.add(h);
      }
    }

    if (conflicted.isEmpty) return;

    final freePool = _kAllFlagIds.where((id) => !used.contains(id)).toList()
      ..shuffle(room.rng);
    int cursor = 0;

    for (final loser in conflicted) {
      final suggestions = <String>[];
      for (int i = 0; i < 6 && (cursor + i) < freePool.length; i++) {
        suggestions.add(freePool[cursor + i]);
      }
      if (cursor < freePool.length) {
        loser.assignedFlagId = freePool[cursor++];
        used.add(loser.assignedFlagId);
      }
      final winner = flagOwners.firstWhere(
        (w) => w.assignedFlagId == loser.preferredFlagId,
        orElse: () => flagOwners.first,
      );
      loser.send({
        'type': 'flag_conflict',
        'takenFlagId': loser.preferredFlagId,
        'winnerName': winner.playerName,
        'assignedFlagId': loser.assignedFlagId,
        'suggestedFlagIds': suggestions,
      });
    }
  }

  void _handlePickConflictFlag(_ConnectedClient client, Map<String, dynamic> data) {
    final room = _rooms[client.roomId];
    if (room == null || room.started) return;
    final picked = data['flagId'] as String?;
    if (picked == null || !_kAllFlagIds.contains(picked)) return;

    final takenByOther = room.humans.any(
      (h) => h.clientId != client.clientId && h.hasFlagPack && h.assignedFlagId == picked,
    );
    if (takenByOther) return;

    client.preferredFlagId = picked;
    client.assignedFlagId = picked;
    room.broadcast({
      'type': 'lobby_update',
      'roomId': room.roomId,
      'roomCode': room.roomCode,
      'isPrivate': room.isPrivate,
      'countdownSec': room.countdownSec,
      'maxPlayers': room.maxPlayers,
      'players': room.lobbyPlayersJson(),
    });
  }

  void _broadcastPublicLobby(_GameRoom room) {
    room.broadcast({
      'type': 'lobby_update',
      'roomId': room.roomId,
      'isPrivate': room.isPrivate,
      'stageNumber': room.stageNumber,
      'mapId': room.mapId,
      'matchPhase': room.matchPhaseName,
      'countdownSec': room.countdownSec,
      'maxPlayers': room.maxPlayers,
      'players': room.lobbyPlayersJson(),
    });
  }

  /// Dynamically merges two waiting public rooms once matchmaking expands to Phase 2 (±35 stages)
  /// or Phase 3 (global cross-stage), so high-stage players (e.g. Stage 100) still fight real
  /// human players (e.g. Stage 90) on a shared map while each winner progresses their OWN stage!
  bool _tryMergePublicRoom(_GameRoom room, {required int maxStageGap}) {
    if (room.isPrivate || room.started || room.humans.isEmpty) return false;
    if (!_rooms.containsKey(room.roomId)) return false;

    _GameRoom? partner;
    int bestGap = 999999;
    for (final other in _rooms.values) {
      if (other.roomId == room.roomId || other.isPrivate || other.started) continue;
      if (other.humans.isEmpty) continue;
      final cap = math.max(room.maxPlayers, other.maxPlayers);
      if (room.humans.length + other.humans.length > cap) continue;
      final gap = (other.stageNumber - room.stageNumber).abs();
      if (gap <= maxStageGap && gap < bestGap) {
        bestGap = gap;
        partner = other;
      }
    }
    if (partner == null) return false;

    // Keep the room with more humans (or higher stageNumber on tie) as the host map!
    final bool keepRoom = room.humans.length > partner.humans.length ||
        (room.humans.length == partner.humans.length &&
            room.stageNumber >= partner.stageNumber);
    final keeper = keepRoom ? room : partner;
    final donor = keepRoom ? partner : room;

    donor.dispose();
    _rooms.remove(donor.roomId);
    keeper.maxPlayers = math.max(keeper.maxPlayers, donor.maxPlayers);
    for (final c in donor.humans) {
      c.roomId = keeper.roomId;
      keeper.humans.add(c);
    }
    donor.humans.clear();

    // Give merged players at least 3s in lobby so they see each other & resolve any flag conflict!
    keeper.countdownSec = math.max(3, math.min(keeper.countdownSec, donor.countdownSec));
    _resolveRoomFlagsInLobby(keeper);
    _broadcastPublicLobby(keeper);

    if (keeper.humans.length >= keeper.maxPlayers) {
      _startMatch(keeper);
    }
    return true;
  }

  void _startLobbyCountdown(_GameRoom room) {
    room.countdownTimer?.cancel();
    room.countdownTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (room.started || room.humans.isEmpty || !_rooms.containsKey(room.roomId)) {
        t.cancel();
        return;
      }
      room.countdownSec -= 1;

      // Expand matchmaking radius live as countdown progresses!
      if (!room.isPrivate) {
        if (room.countdownSec == 8) {
          if (_tryMergePublicRoom(room, maxStageGap: 35) && !_rooms.containsKey(room.roomId)) {
            t.cancel();
            return;
          }
        } else if (room.countdownSec == 4) {
          if (_tryMergePublicRoom(room, maxStageGap: 9999) && !_rooms.containsKey(room.roomId)) {
            t.cancel();
            return;
          }
        }
      }

      if (room.started || !_rooms.containsKey(room.roomId)) {
        t.cancel();
        return;
      }

      if (room.countdownSec <= 0) {
        t.cancel();
        _startMatch(room);
      } else {
        _broadcastPublicLobby(room);
      }
    });
  }

  void _handleStartNow(_ConnectedClient client) {
    final room = _rooms[client.roomId];
    if (room == null || room.started) return;
    if (room.isPrivate && room.hostClientId != client.clientId) return;
    _startMatch(room);
  }

  void _startMatch(_GameRoom room) {
    if (room.started || room.humans.isEmpty) return;
    room.started = true;
    room.countdownTimer?.cancel();
    if (room.roomCode != null) {
      _privateRoomsByCode.remove(room.roomCode);
    }

    final seed = 10000 + room.rng.nextInt(899999);
    final usedColors = <int>{};
    final usedFlags = <String>{};

    for (final h in room.humans) {
      if (h.hasFlagPack) usedFlags.add(h.assignedFlagId);
    }
    final freeFlags = _kAllFlagIds.where((id) => !usedFlags.contains(id)).toList()
      ..shuffle(room.rng);
    int flagCursor = 0;

    String nextUniqueFlag() {
      if (flagCursor < freeFlags.length) {
        return freeFlags[flagCursor++];
      }
      return _kAllFlagIds[room.rng.nextInt(_kAllFlagIds.length)];
    }

    int pickUniqueColor(int preferred) {
      if (!usedColors.contains(preferred)) {
        usedColors.add(preferred);
        return preferred;
      }
      for (final c in _kEmpireColors) {
        if (!usedColors.contains(c)) {
          usedColors.add(c);
          return c;
        }
      }
      return preferred;
    }

    final seats = <Map<String, dynamic>>[];
    int nextArmyId = 2;
    for (final h in room.humans) {
      final aid = nextArmyId++;
      h.armyId = aid;
      final col = pickUniqueColor(h.colorHex);
      h.colorHex = col;
      final fId = h.hasFlagPack ? h.assignedFlagId : nextUniqueFlag();
      seats.add({
        'armyId': aid,
        'isHuman': true,
        'clientId': h.clientId,
        'name': h.playerName,
        'flagId': fId,
        'showFlagFill': h.hasFlagPack,
        'colorHex': col,
        'emblem': h.emblem,
        'avatarId': h.avatarId,
        'avatarFrameId': h.avatarFrameId,
        'rank': h.commanderRank,
      });
    }

    // Automatic AI Backfill for any remaining unfilled seats!
    final anyFlagPack = room.humans.any((h) => h.hasFlagPack);
    final aiNeeded = room.maxPlayers - room.humans.length;
    for (int i = 0; i < aiNeeded; i++) {
      final aid = nextArmyId++;
      final col = pickUniqueColor(_kEmpireColors[(aid - 2) % _kEmpireColors.length]);
      final aiFlag = nextUniqueFlag();
      seats.add({
        'armyId': aid,
        'isHuman': false,
        'clientId': 'ai_$i',
        'name': '',
        'flagId': aiFlag,
        'showFlagFill': anyFlagPack,
        'colorHex': col,
        'emblem': '',
        'rank': 0,
      });
    }

    if (room.teamMode == '2v2_allies' && seats.length >= 4) {
      room.alliances[2] = {3};
      room.alliances[3] = {2};
      room.alliances[4] = {5};
      room.alliances[5] = {4};
    }

    for (final h in room.humans) {
      h.send({
        'type': 'match_start',
        'roomId': room.roomId,
        'seed': seed,
        'yourArmyId': h.armyId,
        'stageNumber': room.stageNumber,
        'mapId': room.mapId,
        'teamMode': room.teamMode,
        'totalArmies': seats.length,
        'seats': seats,
      });
    }
  }

  void _handleGameAction(_ConnectedClient client, Map<String, dynamic> data) {
    final room = _rooms[client.roomId];
    if (room == null || !room.started || client.armyId == null) return;
    final action = data['action'];
    if (action is! Map<String, dynamic>) return;

    final aType = action['type'] as String? ?? '';
    final targetId = (action['targetArmyId'] as num?)?.toInt();
    if (targetId != null) {
      if (aType == 'alliance_accept') {
        room.alliances.putIfAbsent(client.armyId!, () => <int>{}).add(targetId);
        room.alliances.putIfAbsent(targetId, () => <int>{}).add(client.armyId!);
      } else if (aType == 'alliance_break') {
        room.alliances[client.armyId!]?.remove(targetId);
        room.alliances[targetId]?.remove(client.armyId!);
      }
    }

    room.broadcast(
      {
        'type': 'remote_action',
        'fromArmyId': client.armyId,
        'action': action,
      },
      exceptClientId: client.clientId,
    );
  }

  void _handleVoiceState(_ConnectedClient client, Map<String, dynamic> data) {
    final room = _rooms[client.roomId];
    if (room == null || !room.started || client.armyId == null) return;

    final mode = (data['micMode'] as String?) ?? 'off';
    final speaking = (data['isSpeaking'] as bool?) ?? false;
    client.micMode = mode;
    client.isSpeaking = speaking;

    final myAllies = room.alliances[client.armyId!] ?? const <int>{};
    for (final peer in room.humans) {
      if (peer.clientId == client.clientId) continue;
      final peerIsAlly = peer.armyId != null && myAllies.contains(peer.armyId);
      final visibleSpeaking = mode == 'all'
          ? speaking
          : (mode == 'allies' ? (speaking && peerIsAlly) : false);
      peer.send({
        'type': 'voice_state_update',
        'armyId': client.armyId,
        'micMode': mode,
        'isSpeaking': visibleSpeaking,
      });
    }
  }

  void _handleRtcSignal(_ConnectedClient client, Map<String, dynamic> data) {
    final room = _rooms[client.roomId];
    if (room == null || !room.started || client.armyId == null) return;
    final toArmyId = (data['toArmyId'] as num?)?.toInt();
    if (toArmyId == null) return;

    for (final peer in room.humans) {
      if (peer.armyId == toArmyId) {
        peer.send({
          'type': 'rtc_signal',
          'fromArmyId': client.armyId,
          'signalType': data['signalType'],
          'payload': data['payload'],
        });
        break;
      }
    }
  }

  void _leaveCurrentRoom(_ConnectedClient client) {
    final roomId = client.roomId;
    if (roomId == null) return;
    final room = _rooms[roomId];
    client.roomId = null;
    if (room == null) return;

    room.humans.remove(client);
    if (room.humans.isEmpty) {
      room.dispose();
      _rooms.remove(roomId);
      if (room.roomCode != null) {
        _privateRoomsByCode.remove(room.roomCode);
      }
      return;
    }

    if (room.hostClientId == client.clientId) {
      room.hostClientId = room.humans.first.clientId;
    }

    if (!room.started) {
      _resolveRoomFlagsInLobby(room);
      room.broadcast({
        'type': 'lobby_update',
        'roomId': room.roomId,
        'roomCode': room.roomCode,
        'isPrivate': room.isPrivate,
        'countdownSec': room.countdownSec,
        'maxPlayers': room.maxPlayers,
        'players': room.lobbyPlayersJson(),
      });
    } else if (client.armyId != null) {
      room.broadcast({
        'type': 'player_to_ai',
        'armyId': client.armyId,
        'name': client.playerName,
      });
    }
  }

  void _onDisconnect(_ConnectedClient client) {
    _leaveCurrentRoom(client);
    _clients.remove(client.clientId);
  }
}
