import 'package:flutter/material.dart';

/// Thin always-visible strip shown ONLY in a TEST build (BL_TEST_BUILD=true),
/// so nobody mistakes a dev-database install for the real shop.
///
/// It sits above the whole navigator: the strip takes the status-bar inset
/// and the app below gets its top padding removed, so screens lay out as
/// they normally would, just 20px lower.
class TestDataBanner extends StatelessWidget {
  final Widget child;
  const TestDataBanner({super.key, required this.child});

  static const label = 'TEST DATA · not your real shop';

  @override
  Widget build(BuildContext context) {
    final top = MediaQuery.paddingOf(context).top;
    return Column(
      children: [
        Container(
          width: double.infinity,
          color: const Color(0xFFB91C1C),
          padding: EdgeInsets.only(top: top),
          child: const SizedBox(
            height: 20,
            child: Center(
              child: Text(
                label,
                textDirection: TextDirection.ltr,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.8,
                  decoration: TextDecoration.none,
                ),
              ),
            ),
          ),
        ),
        Expanded(
          child: MediaQuery.removePadding(
            context: context,
            removeTop: true,
            child: child,
          ),
        ),
      ],
    );
  }
}
