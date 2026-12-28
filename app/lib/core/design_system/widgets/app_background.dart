import 'package:cashiera/core/design_system/tokens.dart';
import 'package:flutter/widgets.dart';

/// The page background behind every (transparent) scaffold.
class AppBackground extends StatelessWidget {
  const new({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) =>
      ColoredBox(color: AppColors.ground, child: child);
}
