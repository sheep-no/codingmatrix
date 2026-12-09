import 'dart:async';

import 'package:codingmatrix_desktop/application/auth_controller.dart';
import 'package:codingmatrix_desktop/presentation/workbench_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'auth_session_test.dart' show Fixture;
import 'workbench_shell_test.dart' show ShellAuth, useSize;
import 'workflow_test.dart' show WorkflowApi, graph, line;

void main() {
  testWidgets('切到别的页面再切回保留已完成工作流状态', (tester) async {
    useSize(tester, const Size(1400, 1000));
    final source = StreamController<List<int>>();
    addTearDown(source.close);
    final api = WorkflowApi(source.stream);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authControllerProvider.overrideWith(
            (_) => ShellAuth(Fixture())..switchAccount('alice'),
          ),
          authenticatedClientProvider.overrideWithValue(api),
        ],
        child: const MaterialApp(home: WorkbenchPage()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('capabilityNav_workflow')));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('workflowInput')), '任务');
    await tester.tap(find.byKey(const Key('workflowExecute')));
    await tester.pump();
    source.add(line(graph));
    source.add(line({'event': 'workflow_completed', 'status': 'completed'}));
    await tester.pumpAndSettle();
    expect(find.text('状态：已完成'), findsOneWidget);

    await tester.tap(find.byKey(const Key('capabilityNav_agent')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('capabilityNav_workflow')));
    await tester.pumpAndSettle();

    expect(find.text('状态：已完成'), findsOneWidget);
    expect(find.text('状态：连接中'), findsNothing);
  });
}
