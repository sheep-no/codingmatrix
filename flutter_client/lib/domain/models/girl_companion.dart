import '../../utils/server_time.dart';

class EmotionState {
  const EmotionState({
    this.label = 'neutral',
    this.intensity = 0,
    this.confidence = 0,
  });
  final String label;
  final double intensity;
  final double confidence;
  factory EmotionState.fromJson(Map<String, dynamic> j) => EmotionState(
    label: '${j['label'] ?? 'neutral'}',
    intensity: _d(j['intensity']),
    confidence: _d(j['confidence']),
  );
}

class IntentState {
  const IntentState({this.label = 'unknown', this.confidence = 0});
  final String label;
  final double confidence;
  factory IntentState.fromJson(Map<String, dynamic> j) => IntentState(
    label: '${j['label'] ?? 'unknown'}',
    confidence: _d(j['confidence']),
  );
}

const _emotionDisplayLabels = <String, String>{
  'neutral': '平静',
  'happy': '开心',
  'sad': '难过',
  'anxious': '焦虑',
  'stressed': '压力大',
  'tired': '疲惫',
  'angry': '生气',
  'overwhelmed': '不堪重负',
  'focused': '专注',
};

const _intentDisplayLabels = <String, String>{
  'chat': '闲聊',
  'acknowledge': '确认',
  'task_planning': '任务规划',
  'task_execution': '执行任务',
  'task_review': '任务复盘',
  'task_blocked': '遇到阻塞',
  'rest_request': '想休息',
  'help_request': '寻求帮助',
  'remember_preference': '记住偏好',
};

extension EmotionStateDisplay on EmotionState {
  String get displayLabel => _emotionDisplayLabels[label] ?? '平静';
}

extension IntentStateDisplay on IntentState {
  bool get isUnknown => label == 'unknown' || label.isEmpty;
  String get displayLabel => _intentDisplayLabels[label] ?? label;
}

class MemoryCandidate {
  const MemoryCandidate({
    this.id,
    this.key = '',
    this.value = '',
    this.confidence = 0,
    this.source = 'conversation',
  });
  final String? id;
  final String key, value, source;
  final double confidence;
  factory MemoryCandidate.fromJson(Map<String, dynamic> j) => MemoryCandidate(
    id: j['id']?.toString(),
    key: '${j['key'] ?? ''}',
    value: '${j['value'] ?? ''}',
    confidence: _d(j['confidence']),
    source: '${j['source'] ?? 'conversation'}',
  );
}

class VoiceState {
  const VoiceState({this.status = 'disabled', this.provider, this.confidence});
  final String status;
  final String? provider;
  final double? confidence;
  factory VoiceState.fromJson(Map<String, dynamic> j) => VoiceState(
    status: '${j['status'] ?? 'disabled'}',
    provider: j['provider']?.toString(),
    confidence: j['confidence'] == null ? null : _d(j['confidence']),
  );
}

class CompanionTurnResponse {
  const CompanionTurnResponse({
    this.text = '',
    this.turnId,
    this.conversationId,
    this.emotion = const EmotionState(),
    this.intent = const IntentState(),
    this.memories = const [],
    this.voiceInput = const VoiceState(),
    this.voiceOutput = const VoiceState(),
    this.stateRevision = 0,
  });
  final String text;
  final String? turnId, conversationId;
  final EmotionState emotion;
  final IntentState intent;
  final List<MemoryCandidate> memories;
  final VoiceState voiceInput, voiceOutput;
  final int stateRevision;
  factory CompanionTurnResponse.fromJson(Map<String, dynamic> j) =>
      CompanionTurnResponse(
        text: '${j['assistant_text'] ?? ''}',
        turnId: j['turn_id']?.toString(),
        conversationId: j['conversation_id']?.toString(),
        emotion: EmotionState.fromJson(
          Map<String, dynamic>.from(j['emotion'] ?? {}),
        ),
        intent: IntentState.fromJson(
          Map<String, dynamic>.from(j['intent'] ?? {}),
        ),
        memories: [
          for (final x in (j['memory_candidates'] as List? ?? const []))
            MemoryCandidate.fromJson(Map<String, dynamic>.from(x)),
        ],
        voiceInput: VoiceState.fromJson(
          Map<String, dynamic>.from(j['voice_input'] ?? {}),
        ),
        voiceOutput: VoiceState.fromJson(
          Map<String, dynamic>.from(j['voice_output'] ?? {}),
        ),
        stateRevision: int.tryParse('${j['state_revision'] ?? 0}') ?? 0,
      );
}

class GirlCharacter {
  const GirlCharacter({
    required this.id,
    required this.name,
    this.description = '',
    this.tags = const [],
    this.avatarColor,
  });
  final String id, name, description;
  final List<String> tags;
  // Set by custom characters; built-in characters fall back to the SVG endpoint.
  final String? avatarColor;
  factory GirlCharacter.fromJson(Map<String, dynamic> j) => GirlCharacter(
    id: '${j['id']}',
    name: '${j['name'] ?? j['id']}',
    description: '${j['description'] ?? ''}',
    tags: [for (final x in (j['tags'] as List? ?? const [])) '$x'],
    avatarColor: j['avatar_color']?.toString(),
  );
}

class CompanionMemory {
  const CompanionMemory({
    required this.id,
    this.key = '',
    this.value = '',
    this.confidence = 0,
    this.source = '',
    this.status = 'confirmed',
    this.visibility = 'companion_allowed',
  });
  final String id, key, value, source, status, visibility;
  final int confidence;
  factory CompanionMemory.fromJson(Map<String, dynamic> j) => CompanionMemory(
    id: '${j['id']}',
    key: '${j['key'] ?? ''}',
    value: '${j['value'] ?? ''}',
    confidence: int.tryParse('${j['confidence'] ?? 0}') ?? 0,
    source: '${j['source'] ?? ''}',
    status: '${j['status'] ?? 'confirmed'}',
    visibility: '${j['visibility'] ?? 'companion_allowed'}',
  );
}

class GirlHistory {
  const GirlHistory({
    required this.id,
    required this.role,
    required this.content,
    this.createdAt,
    this.emotionLabel,
    this.intentLabel,
    this.voiceReceived = false,
  });
  final String id, role, content;
  final DateTime? createdAt;
  // Per-turn companion metadata. Keeping it on the message (instead of a single
  // top-level slot) lets the chips stay attached to the reply they describe.
  final String? emotionLabel;
  final String? intentLabel;
  final bool voiceReceived;
  factory GirlHistory.fromJson(Map<String, dynamic> j) => GirlHistory(
    id: '${j['id']}',
    role: '${j['role'] ?? 'assistant'}',
    content: '${j['content'] ?? ''}',
    createdAt: parseServerTime(j['created_at']),
    emotionLabel: j['emotion_label']?.toString(),
    intentLabel: j['intent_label']?.toString(),
    voiceReceived: j['voice_received'] == true,
  );
}

class GirlPreference {
  const GirlPreference({
    required this.id,
    required this.key,
    required this.value,
  });
  final String id, key, value;
  factory GirlPreference.fromJson(Map<String, dynamic> j) => GirlPreference(
    id: '${j['id']}',
    key: '${j['key'] ?? j['preference_key'] ?? ''}',
    value: '${j['value'] ?? j['preference_value'] ?? ''}',
  );
}

double _d(dynamic v) => double.tryParse('$v') ?? 0;
