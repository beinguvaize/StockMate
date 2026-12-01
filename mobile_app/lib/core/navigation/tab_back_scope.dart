import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mobile_app/core/navigation/tab_history.dart';

/// Android back for a tabbed shell. Wrap the shell's Scaffold.
///
/// `canPop` is true only when the next back should leave the app. A drawer
/// that is open is closed first. Pushed routes sit above this one, so they are
/// untouched (and iOS swipe-back keeps working).
class TabBackScope extends StatefulWidget {
  const TabBackScope({
    super.key,
    required this.history,
    required this.currentId,
    required this.visibleIds,
    required this.onGoTo,
    required this.scaffoldKey,
    required this.child,
    this.hintText = 'Press back again to exit',
  });

  final TabHistory history;
  final String currentId;
  final List<String> visibleIds;
  final void Function(String id) onGoTo;
  final GlobalKey<ScaffoldState> scaffoldKey;
  final String hintText;
  final Widget child;

  @override
  State<TabBackScope> createState() => _TabBackScopeState();
}

class _TabBackScopeState extends State<TabBackScope> {
  Timer? _disarm;

  @override
  void dispose() {
    _disarm?.cancel();
    super.dispose();
  }

  void _onBack(bool didPop, Object? result) {
    if (didPop) return;
    final scaffold = widget.scaffoldKey.currentState;
    if (scaffold != null && scaffold.isDrawerOpen) {
      scaffold.closeDrawer();
      return;
    }
    final d = widget.history.back(widget.currentId, widget.visibleIds);
    switch (d.kind) {
      case BackKind.goToTab:
        widget.onGoTo(d.tabId!);
      case BackKind.showExitHint:
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(
            content: Text(widget.hintText),
            duration: widget.history.exitWindow,
          ));
        _disarm?.cancel();
        _disarm = Timer(widget.history.exitWindow, () {
          if (mounted) setState(() {});
        });
        setState(() {}); // canPop is now true
      case BackKind.exit:
        break; // unreachable while canPop is true
    }
  }

  @override
  Widget build(BuildContext context) {
    final drawerOpen = widget.scaffoldKey.currentState?.isDrawerOpen ?? false;
    final canPop = !drawerOpen &&
        widget.history.willExit(widget.currentId, widget.visibleIds);
    return PopScope(
      canPop: canPop,
      onPopInvokedWithResult: _onBack,
      child: widget.child,
    );
  }
}
