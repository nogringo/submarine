import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../context.dart';
import '../theme/theme.dart';
import 'sonar.dart';

/// A page centered on the sonar and the wordmark, with [children] under them.
/// The sonar shrinks from [sonarSize] down to 120 before the page scrolls.
class SonarPage extends StatelessWidget {
  const SonarPage({super.key, required this.sonarSize, required this.children});

  final double sonarSize;
  final List<Widget> children;

  static const _padding = 24.0;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, viewport) => SingleChildScrollView(
            padding: const EdgeInsets.all(_padding),
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 360,
                  minHeight: max(0.0, viewport.maxHeight - 2 * _padding),
                ),
                child: IntrinsicHeight(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Flexible(child: _ShrinkingSonar(maxSize: sonarSize)),
                      const SizedBox(height: 32),
                      Text(
                        'SUBMARINE',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontFamily: wordmarkFont,
                          fontSize: 40,
                          letterSpacing: 3,
                          color: context.palette.text,
                        ),
                      ),
                      const SizedBox(height: 8),
                      ...children,
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ShrinkingSonar extends StatelessWidget {
  const _ShrinkingSonar({required this.maxSize});

  final double maxSize;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(minHeight: 120, maxHeight: maxSize),
      // Positioned, the LayoutBuilder stays out of IntrinsicHeight's measure,
      // which then counts the sonar at its 120 minimum.
      child: Stack(
        children: [
          Positioned.fill(
            child: LayoutBuilder(
              builder: (context, box) =>
                  Center(child: Sonar(size: box.biggest.shortestSide)),
            ),
          ),
        ],
      ),
    );
  }
}
