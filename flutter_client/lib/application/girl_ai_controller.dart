import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'auth_controller.dart';
import '../domain/models/girl_companion.dart';
import '../infrastructure/girl/girl_ai_client.dart';

class GirlAiState {
  const GirlAiState({
    this.character = 'gentle',
    this.messages = const [],
    this.characters = const [],
    this.loading = false,
    this.error,
    this.emotion,
    this.intent,
    this.memoryCandidates = const [],
    this.busyMemoryIds = const {},
    this.history = const [],
    this.customCharacters = const [],
    this.memories = const [],
    this.preferences = const [],
    this.voiceInput,
    this.busyIds = const {},
    this.canRetryTurn = false,
    this.customCharactersLoading = false,
  });
  final String character;
  final List<GirlHistory> messages;
  final List<GirlCharacter> characters;
  final bool loading;
  final String? error;
  final EmotionState? emotion;
  final IntentState? intent;
  final List<MemoryCandidate> memoryCandidates;
  // Ids of memory candidates with an in-flight confirm/delete request.
  final Set<String> busyMemoryIds;
  final List<GirlHistory> history;
  // User-owned custom characters, addressed by the backend `custom_<id>` prefix.
  final List<GirlCharacter> customCharacters;
  // Confirmed/candidate memories and preferences saved for this account.
  final List<CompanionMemory> memories;
  final List<GirlPreference> preferences;
  final VoiceState? voiceInput;
  // Ids of library rows (memory/preference/character) with an in-flight request.
  final Set<String> busyIds;
  // True after a turn failed in a way the user can retry without retyping.
  final bool canRetryTurn;
  final bool customCharactersLoading;
  // Display name of the active role, falling back to the generic label before
  // the character list has loaded.
  String get characterName {
    for (final c in characters) {
      if (c.id == character) return c.name;
    }
    return '伴侣';
  }
  GirlAiState copyWith({
    String? character,
    List<GirlHistory>? messages,
    List<GirlCharacter>? characters,
    bool? loading,
    String? error,
    EmotionState? emotion,
    IntentState? intent,
    List<MemoryCandidate>? memoryCandidates,
    Set<String>? busyMemoryIds,
    List<GirlHistory>? history,
    List<GirlCharacter>? customCharacters,
    List<CompanionMemory>? memories,
    List<GirlPreference>? preferences,
    VoiceState? voiceInput,
    Set<String>? busyIds,
    bool? canRetryTurn,
    bool? customCharactersLoading,
  }) => GirlAiState(
    character: character ?? this.character,
    messages: messages ?? this.messages,
    characters: characters ?? this.characters,
    loading: loading ?? this.loading,
    error: error,
    emotion: emotion ?? this.emotion,
    intent: intent ?? this.intent,
    memoryCandidates: memoryCandidates ?? this.memoryCandidates,
    busyMemoryIds: busyMemoryIds ?? this.busyMemoryIds,
    history: history ?? this.history,
    customCharacters: customCharacters ?? this.customCharacters,
    memories: memories ?? this.memories,
    preferences: preferences ?? this.preferences,
    voiceInput: voiceInput ?? this.voiceInput,
    busyIds: busyIds ?? this.busyIds,
    canRetryTurn: canRetryTurn ?? this.canRetryTurn,
    customCharactersLoading:
        customCharactersLoading ?? this.customCharactersLoading,
  );
}

final girlAiControllerProvider =
    NotifierProvider<GirlAiController, GirlAiState>(GirlAiController.new);

// Character avatars are served as SVG; fetch them through the authenticated
// client so tests and account switches go through the same transport.
final girlAvatarProvider = FutureProvider.autoDispose.family<String, String>(
  (ref, id) =>
      GirlAiClient(ref.read(authenticatedClientProvider)).avatarSvg(id),
);

class GirlAiController extends Notifier<GirlAiState> {
  GirlAiController({this.turnIdleTimeout = const Duration(seconds: 60)});

  // The backend sends a heartbeat every 10 seconds while it waits for the
  // provider. A per-event timeout therefore never fires, because every
  // heartbeat resets it. Bound the total time since the stream started instead;
  // heartbeats must not extend this deadline.
  final Duration turnIdleTimeout;
  int _generation = 0;
  // Bumped when this notifier's scope is torn down (account switch or scope
  // disposal). Requests started under the previous scope must not write into
  // the new one, and this notifier instance is reused across rebuilds, so a
  // one-way flag would stay latched and mute every later request.
  int _epoch = 0;
  String? _retryText;
  String? _retryTurnId;
  bool _retryVoice = false;
  GirlAiClient get api => GirlAiClient(ref.read(authenticatedClientProvider));
  @override
  GirlAiState build() {
    _retryText = null;
    _retryTurnId = null;
    _retryVoice = false;
    ref.watch(
      authControllerProvider.select((auth) => auth.session?.accessTokenRef),
    );
    ref.onDispose(() {
      _generation++;
      _epoch++;
    });
    return const GirlAiState();
  }

  Future<void> load() async {
    final g = ++_generation;
    state = state.copyWith(loading: true, error: null);
    try {
      final c = await api.characters();
      if (g == _generation) {
        state = state.copyWith(characters: c, loading: false);
      }
    } catch (e) {
      if (g == _generation) state = state.copyWith(loading: false, error: '$e');
    }
  }

  Future<void> send(String text) => _turn(text, voice: false);

  // The voice endpoint accepts a normalized transcription and runs it through
  // the same companion turn, surfacing `voice_input` on the response.
  Future<void> sendVoice(String text) => _turn(text, voice: true);

  Future<void> retryLastTurn() async {
    final text = _retryText;
    if (text == null || state.loading) return;
    await _turn(
      text,
      voice: _retryVoice,
      turnId: _retryTurnId,
      appendUser: false,
    );
  }

  Future<void> _turn(
    String text, {
    required bool voice,
    String? turnId,
    bool appendUser = true,
  }) async {
    if (text.trim().isEmpty || state.loading) return;
    final g = ++_generation;
    final requestTurnId =
        turnId ?? 'girlai-turn-${DateTime.now().microsecondsSinceEpoch}';
    _retryText = text.trim();
    _retryTurnId = requestTurnId;
    _retryVoice = voice;
    state = state.copyWith(
      loading: true,
      error: null,
      canRetryTurn: false,
      messages: [
        if (appendUser) ...[
          ...state.messages,
          GirlHistory(id: 'local', role: 'user', content: text),
        ] else
          ...state.messages,
      ],
    );
    try {
      final events = voice
          ? api.transcribeStream(
              text.trim(),
              state.character,
              turnId: requestTurnId,
            )
          : api.turnStream(text.trim(), state.character, turnId: requestTurnId);
      CompanionTurnResponse? response;
      // Drop heartbeats before applying the timeout: they keep the HTTP
      // connection alive but must not reset the deadline. With them removed,
      // `timeout` measures the wait for the first meaningful event, and it also
      // catches a stream that goes completely silent.
      final meaningful = events.where((event) {
        final type = '${event['event'] ?? ''}';
        return type != 'heartbeat' && type != 'accepted';
      });
      await for (final event in meaningful.timeout(turnIdleTimeout)) {
        if (g != _generation) return;
        final type = '${event['event'] ?? ''}';
        if (type == 'error') {
          throw StateError('${event['message'] ?? 'AI 服务暂时不可用，请稍后重试'}');
        }
        if (type != 'turn') continue;
        final data = event['data'];
        if (data is Map) {
          response = CompanionTurnResponse.fromJson(
            Map<String, dynamic>.from(data),
          );
        }
      }
      if (response == null) {
        throw const FormatException('响应提前结束，请点击重试');
      }
      _applyTurn(response, g);
    } catch (e) {
      if (g != _generation) return;
      // The stream can drop after the server already persisted the turn. Replay
      // the same turn id once: the backend reservation returns the stored turn
      // instead of generating a duplicate, so a completed reply is recovered
      // without asking the user to reconcile manually.
      if (_isUnknownOutcome(e) &&
          await _reconcileTurn(text.trim(), requestTurnId, g)) {
        return;
      }
      if (g != _generation) return;
      state = state.copyWith(
        loading: false,
        error: _turnFailureText(e),
        canRetryTurn: true,
      );
    }
  }

  void _applyTurn(CompanionTurnResponse response, int g) {
    if (g != _generation) return;
    _retryText = null;
    _retryTurnId = null;
    // An empty reply would leave the user staring at their own bubble with no
    // explanation, so surface it as a retryable failure instead.
    if (response.text.trim().isEmpty) {
      state = state.copyWith(
        loading: false,
        error: 'AI 未返回内容，请点击重试',
        canRetryTurn: true,
      );
      return;
    }
    state = state.copyWith(
      loading: false,
      canRetryTurn: false,
      emotion: response.emotion,
      intent: response.intent,
      voiceInput: response.voiceInput,
      memoryCandidates: response.memories,
      messages: [
        ...state.messages,
        GirlHistory(
          id: response.turnId ?? 'local',
          role: 'assistant',
          content: response.text,
          emotionLabel: response.emotion.displayLabel,
          intentLabel: response.intent.isUnknown
              ? null
              : response.intent.displayLabel,
          voiceReceived: response.voiceInput.status == 'received',
        ),
      ],
    );
  }

  Future<bool> _reconcileTurn(String text, String turnId, int g) async {
    try {
      final response = await api.turn(
        text,
        state.character,
        turnId: turnId,
        // A completed or degraded turn is replayed immediately; this short
        // limit only bounds the case where the original turn still runs.
        timeout: const Duration(seconds: 12),
      );
      if (g != _generation) return false;
      _applyTurn(response, g);
      return true;
    } catch (_) {
      return false;
    }
  }

  void select(String id) => state = state.copyWith(character: id);

  // Selecting a custom character also pins it into the picker so the main page
  // reflects the active role even though /characters only lists built-ins.
  void useCharacter(GirlCharacter character) {
    final characters = state.characters.any((x) => x.id == character.id)
        ? state.characters
        : [...state.characters, character];
    state = state.copyWith(characters: characters, character: character.id);
  }

  Future<void> loadHistory({String? query}) async {
    final epoch = _epoch;
    try {
      final records = query == null || query.trim().isEmpty
          ? await api.history()
          : await api.search(query.trim());
      if (epoch != _epoch) return;
      state = state.copyWith(history: records, error: null);
    } catch (e) {
      if (epoch != _epoch) return;
      state = state.copyWith(error: '$e');
    }
  }

  // Load a past conversation into the active chat so the user can keep talking
  // from where it stopped. Records arrive newest-first, so reverse them.
  void continueConversation(List<GirlHistory> records) {
    state = state.copyWith(
      messages: List.of(records.reversed),
      error: null,
    );
  }

  Future<void> confirmMemory(MemoryCandidate memory) async {
    final id = memory.id;
    if (id == null || state.busyMemoryIds.contains(id)) return;
    final epoch = _epoch;
    state = state.copyWith(busyMemoryIds: {...state.busyMemoryIds, id});
    try {
      await api.confirmMemory(id, key: memory.key, value: memory.value);
      if (epoch != _epoch) return;
      state = state.copyWith(
        memoryCandidates: state.memoryCandidates
            .where((item) => item.id != id)
            .toList(),
        error: null,
      );
    } catch (e) {
      if (epoch != _epoch) return;
      state = state.copyWith(error: '$e');
    } finally {
      if (epoch == _epoch) {
        state = state.copyWith(
          error: state.error,
          busyMemoryIds: {...state.busyMemoryIds}..remove(id),
        );
      }
    }
  }

  Future<void> deleteMemory(MemoryCandidate memory) async {
    final id = memory.id;
    if (id == null || state.busyMemoryIds.contains(id)) return;
    final epoch = _epoch;
    state = state.copyWith(busyMemoryIds: {...state.busyMemoryIds, id});
    try {
      await api.deleteMemory(id);
      if (epoch != _epoch) return;
      state = state.copyWith(
        memoryCandidates: state.memoryCandidates
            .where((item) => item.id != id)
            .toList(),
        error: null,
      );
    } catch (e) {
      if (epoch != _epoch) return;
      state = state.copyWith(error: '$e');
    } finally {
      if (epoch == _epoch) {
        state = state.copyWith(
          error: state.error,
          busyMemoryIds: {...state.busyMemoryIds}..remove(id),
        );
      }
    }
  }

  // ---- Custom characters -------------------------------------------------

  Future<void> loadCustomCharacters() async {
    final epoch = _epoch;
    state = state.copyWith(customCharactersLoading: true);
    try {
      final list = await api.customCharacters();
      if (epoch != _epoch) return;
      state = state.copyWith(
        customCharactersLoading: false,
        customCharacters: [
          for (final c in list)
            GirlCharacter(
              id: 'custom_${c.id}',
              name: c.name,
              description: c.description,
              tags: c.tags,
              avatarColor: c.avatarColor,
            ),
        ],
        error: null,
      );
    } catch (e) {
      if (epoch != _epoch) return;
      state = state.copyWith(customCharactersLoading: false, error: '$e');
    }
  }

  Future<bool> createCharacter(Map<String, dynamic> body) async {
    const key = 'character:create';
    if (state.busyIds.contains(key)) return false;
    final epoch = _epoch;
    state = state.copyWith(busyIds: {...state.busyIds, key});
    try {
      await api.createCharacter(body);
      if (epoch != _epoch) return false;
      await loadCustomCharacters();
      return epoch == _epoch;
    } catch (e) {
      if (epoch == _epoch) state = state.copyWith(error: '$e');
      return false;
    } finally {
      if (epoch == _epoch) {
        state = state.copyWith(
          error: state.error,
          busyIds: {...state.busyIds}..remove(key),
        );
      }
    }
  }

  Future<void> deleteCharacter(String id) async {
    if (state.busyIds.contains(id)) return;
    final epoch = _epoch;
    state = state.copyWith(busyIds: {...state.busyIds, id});
    try {
      const prefix = 'custom_';
      final raw = id.startsWith(prefix) ? id.substring(prefix.length) : id;
      await api.deleteCharacter(raw);
      if (epoch != _epoch) return;
      state = state.copyWith(
        customCharacters: state.customCharacters
            .where((c) => c.id != id)
            .toList(),
        error: null,
      );
    } catch (e) {
      if (epoch != _epoch) return;
      state = state.copyWith(error: '$e');
    } finally {
      if (epoch == _epoch) {
        state = state.copyWith(
          error: state.error,
          busyIds: {...state.busyIds}..remove(id),
        );
      }
    }
  }

  // ---- Saved memories and preferences ------------------------------------

  Future<void> loadMemories() async {
    final epoch = _epoch;
    try {
      final page = await api.memories();
      if (epoch != _epoch) return;
      state = state.copyWith(
        memories: [
          for (final x in (page['memories'] as List? ?? const []))
            CompanionMemory.fromJson(Map<String, dynamic>.from(x)),
        ],
        error: null,
      );
    } catch (e) {
      if (epoch != _epoch) return;
      state = state.copyWith(error: '$e');
    }
  }

  Future<void> removeMemory(String id) async {
    if (state.busyIds.contains(id)) return;
    final epoch = _epoch;
    state = state.copyWith(busyIds: {...state.busyIds, id});
    try {
      await api.deleteMemory(id);
      if (epoch != _epoch) return;
      state = state.copyWith(
        memories: state.memories.where((m) => m.id != id).toList(),
        memoryCandidates: state.memoryCandidates
            .where((m) => m.id != id)
            .toList(),
        error: null,
      );
    } catch (e) {
      if (epoch != _epoch) return;
      state = state.copyWith(error: '$e');
    } finally {
      if (epoch == _epoch) {
        state = state.copyWith(
          error: state.error,
          busyIds: {...state.busyIds}..remove(id),
        );
      }
    }
  }

  Future<void> loadPreferences() async {
    final epoch = _epoch;
    try {
      final data = await api.preferences();
      if (epoch != _epoch) return;
      state = state.copyWith(
        preferences: [
          for (final x in (data['preferences'] as List? ?? const []))
            GirlPreference.fromJson(Map<String, dynamic>.from(x)),
        ],
        error: null,
      );
    } catch (e) {
      if (epoch != _epoch) return;
      state = state.copyWith(error: '$e');
    }
  }

  Future<void> removePreference(String id) async {
    if (state.busyIds.contains(id)) return;
    final epoch = _epoch;
    state = state.copyWith(busyIds: {...state.busyIds, id});
    try {
      await api.deletePreference(id);
      if (epoch != _epoch) return;
      state = state.copyWith(
        preferences: state.preferences.where((p) => p.id != id).toList(),
        error: null,
      );
    } catch (e) {
      if (epoch != _epoch) return;
      state = state.copyWith(error: '$e');
    } finally {
      if (epoch == _epoch) {
        state = state.copyWith(
          error: state.error,
          busyIds: {...state.busyIds}..remove(id),
        );
      }
    }
  }

  // ---- History -----------------------------------------------------------

  Future<void> deleteHistoryRecords({
    List<String> ids = const [],
    bool all = false,
  }) async {
    if (!all && ids.isEmpty) return;
    final epoch = _epoch;
    try {
      await api.deleteHistory(ids: ids, all: all);
      if (epoch != _epoch) return;
      state = state.copyWith(
        history: all
            ? const []
            : state.history.where((r) => !ids.contains(r.id)).toList(),
        error: null,
      );
    } catch (e) {
      if (epoch != _epoch) return;
      state = state.copyWith(error: '$e');
    }
  }
}

String _turnFailureText(Object error) {
  final text = _stripExceptionPrefix('$error');
  // A slow provider is not a network drop. The backend wraps provider
  // timeouts/retries and reports them as a service problem; surfacing that
  // keeps the retry advice accurate instead of blaming the user's connection.
  if (text.contains('TimeoutException') ||
      text.contains('响应超时') ||
      text.contains('请求超时') ||
      text.contains('等待回复超时')) {
    return '等待 AI 回复超时，服务可能繁忙，请点击重试';
  }
  if (text.contains('SocketException') ||
      text.contains('connection lost') ||
      text.contains('连接中断') ||
      text.contains('结果未知')) {
    return '网络中断，请点击重试';
  }
  if (text.contains('响应提前结束')) return '回复传输中断，请点击重试';
  if (text.contains('AI 服务暂时不可用') ||
      text.contains('服务暂不可用') ||
      text.contains('服务不可用')) {
    // Keep the backend's wording when it already tells the user to retry;
    // only add the missing retry hint to bare service errors.
    return text.contains('重试') ? text : 'AI 服务暂时不可用，请稍后点击重试';
  }
  if (text.contains('正在处理或已失败')) return '上一条回复仍在处理，请稍后再试';
  return text;
}

/// Dart's `StateError`/`Exception`/`FormatException` prefix `toString()` with
/// "Bad state: ", "Exception: " and friends. The UI should show the server's
/// message, so strip the wrapper before display.
String _stripExceptionPrefix(String text) {
  for (final prefix in const [
    'Bad state: ',
    'StateError: ',
    'Exception: ',
    'FormatException: ',
  ]) {
    if (text.startsWith(prefix)) return text.substring(prefix.length);
  }
  return text;
}

bool _isUnknownOutcome(Object error) {
  final text = '$error';
  return text.contains('SocketException') ||
      text.contains('connection lost') ||
      text.contains('连接中断') ||
      text.contains('结果未知') ||
      text.contains('响应连接中断') ||
      text.contains('TimeoutException') ||
      text.contains('响应超时') ||
      text.contains('响应提前结束');
}
