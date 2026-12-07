import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/navigation/tab_back_scope.dart';
import 'package:mobile_app/core/navigation/tab_history.dart';

/// A minimal shell wired the way DashboardScreen wires TabBackScope.
class _Shell extends StatefulWidget {
  const _Shell(this.history);
  final TabHistory history;
  @override
  State<_Shell> createState() => _ShellState();
}

class _ShellState extends State<_Shell> {
  static const ids = ['home', 'sales', 'more'];
  final key = GlobalKey<ScaffoldState>();
  String current = 'home';

  void go(String id) {
    widget.history.visit(current, id);
    setState(() => current = id);
  }

  @override
  Widget build(BuildContext context) => TabBackScope(
        history: widget.history,
        currentId: current,
        visibleIds: ids,
        onGoTo: (id) => setState(() => current = id),
        scaffoldKey: key,
        child: Scaffold(
          key: key,
          onDrawerChanged: (_) => setState(() {}),
          drawer: const Drawer(child: Text('drawer')),
          body: Column(children: [
            Text('on:$current'),
            for (final id in ids)
              TextButton(onPressed: () => go(id), child: Text('go-$id')),
            TextButton(
              onPressed: () => Navigator.push(context,
                  MaterialPageRoute(builder: (_) => const Text('pushed'))),
              child: const Text('push'),
            ),
          ]),
        ),
      );
}

void main() {
  late DateTime clock;
  late TabHistory h;
  late List<MethodCall> calls;

  Future<void> pumpShell(WidgetTester t) async {
    calls = [];
    t.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (c) async {
      calls.add(c);
      return null;
    });
    addTearDown(() => t.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    clock = DateTime(2026, 11, 30);
    h = TabHistory(now: () => clock);
    await t.pumpWidget(MaterialApp(home: _Shell(h)));
  }

  Future<void> back(WidgetTester t) async {
    await t.binding.handlePopRoute();
    await t.pump();
  }

  bool exited() => calls.any((c) => c.method == 'SystemNavigator.pop');

  testWidgets('walks back through tabs then home, no exit', (t) async {
    await pumpShell(t);
    await t.tap(find.text('go-sales'));
    await t.tap(find.text('go-more'));
    await t.pump();
    await back(t);
    expect(find.text('on:sales'), findsOneWidget);
    await back(t);
    expect(find.text('on:home'), findsOneWidget);
    expect(exited(), isFalse);
  });

  testWidgets('home: hint then exit on second press', (t) async {
    await pumpShell(t);
    await back(t);
    expect(find.text('Press back again to exit'), findsOneWidget);
    expect(exited(), isFalse);
    await back(t);
    expect(exited(), isTrue);
  });

  testWidgets('hint expires after 2 seconds', (t) async {
    await pumpShell(t);
    await back(t);
    clock = clock.add(const Duration(seconds: 3));
    await t.pump(const Duration(seconds: 3));
    await back(t);
    expect(exited(), isFalse);
  });

  testWidgets('open drawer closes first, even when armed', (t) async {
    await pumpShell(t);
    await back(t); // armed
    final state = t.state<ScaffoldState>(find.byType(Scaffold));
    state.openDrawer();
    await t.pumpAndSettle();
    await back(t);
    await t.pumpAndSettle();
    expect(state.isDrawerOpen, isFalse);
    expect(exited(), isFalse);
  });

  testWidgets('pushed route pops without touching tab history', (t) async {
    await pumpShell(t);
    await t.tap(find.text('go-sales'));
    await t.tap(find.text('push'));
    await t.pumpAndSettle();
    await back(t);
    await t.pumpAndSettle();
    expect(find.text('on:sales'), findsOneWidget);
    expect(h.entries, ['home']);
    expect(exited(), isFalse);
  });
}
