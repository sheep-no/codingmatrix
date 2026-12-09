import 'package:flutter_test/flutter_test.dart';
import 'package:codingmatrix_desktop/infrastructure/chat/chat_client.dart';
import 'agent_delivery_test.dart' show DeliveryApi;

void main() {
  test('同步聊天发送网页端契约并续接 conversation_id', () async {
    final requests = <Object?>[];
    final client = ChatClient(
      DeliveryApi((path, method, body) async {
        expect(path, '/api/v1/chat');
        expect(method, 'POST');
        requests.add(body);
        return {'response': '你好，我是助手。', 'conversation_id': 42};
      }),
    );

    final first = await client.send(prompt: '你好');
    final second = await client.send(
      prompt: '继续',
      conversationId: first.conversationId,
    );

    expect(first.text, '你好，我是助手。');
    expect(first.conversationId, 42);
    expect((requests[0] as Map)['stream'], false);
    expect((requests[1] as Map)['conversation_id'], 42);
    expect(second.conversationId, 42);
  });

  test('聊天请求携带用户 Provider Key Token', () async {
    final requests = <Object?>[];
    final client = ChatClient(
      DeliveryApi((path, method, body) async {
        requests.add(body);
        return {'response': 'ok'};
      }),
    );

    await client.send(prompt: '你好', apiKeyToken: 'key-token-123');

    expect((requests.single as Map)['api_key_token'], 'key-token-123');
  });

  test('聊天历史读取网页端 items 契约', () async {
    final client = ChatClient(
      DeliveryApi((path, method, body) async {
        expect(path, '/api/v1/conversations?limit=20&offset=0');
        expect(method, 'GET');
        expect(body, isNull);
        return {
          'items': [
            {
              'conversation_id': 7,
              'prompt': '第一次提问',
              'created_at': '2026-11-20T03:41:00',
              'message_count': 3,
            },
          ],
        };
      }),
    );

    final items = await client.history();
    expect(items.single.id, 7);
    expect(items.single.title, '第一次提问');
    expect(items.single.prompt, '第一次提问');
    expect(items.single.createdAt, '2026-11-20T03:41:00');
    expect(items.single.messageCount, 3);
  });

  test('重命名和删除会话按 conversation_id 调用', () async {
    final requests = <String>[];
    final client = ChatClient(
      DeliveryApi((path, method, body) async {
        requests.add('$method $path');
        if (method == 'PATCH') {
          expect((body as Map)['title'], '新标题');
        }
        return <String, dynamic>{};
      }),
    );

    await client.renameConversation(7, '新标题');
    await client.deleteConversation(7);

    expect(requests, [
      'PATCH /api/v1/conversations/7',
      'DELETE /api/v1/conversations/7',
    ]);
  });

  test('聊天详情发送 conversation_id 并解析消息', () async {
    final client = ChatClient(
      DeliveryApi((path, method, body) async {
        expect(path, '/api/v1/conversation/history');
        expect((body as Map)['conversation_id'], 7);
        return {
          'conversation_id': 7,
          'items': [
            {'prompt': '你好', 'response': '你好！'},
          ],
        };
      }),
    );
    final messages = await client.detail(7);
    expect(messages.map((message) => message.text), ['你好', '你好！']);
    expect(messages.first.fromUser, true);
    expect(messages.last.fromUser, false);
  });

  test('详情展开回答为空时不产生空消息', () async {
    final client = ChatClient(
      DeliveryApi((path, method, body) async {
        return {
          'conversation_id': 7,
          'items': [
            {'prompt': '只有提问', 'response': ''},
          ],
        };
      }),
    );
    final messages = await client.detail(7);
    expect(messages.single.text, '只有提问');
    expect(messages.single.fromUser, true);
  });
}
