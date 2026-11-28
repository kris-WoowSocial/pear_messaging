import 'package:flutter/widgets.dart';

/// Owns a [TextEditingController] created for a one-off sheet/dialog and
/// disposes it when the route content is actually unmounted — after its
/// close animation. Disposing when the `Get.bottomSheet` / `Get.dialog`
/// future resolves is too early: that happens at pop time, while the
/// TextField is still painted by the exit transition ("A
/// TextEditingController was used after being disposed").
class DisposesController extends StatefulWidget {
  const DisposesController({
    super.key,
    required this.controller,
    required this.child,
  });

  final TextEditingController controller;
  final Widget child;

  @override
  State<DisposesController> createState() => _DisposesControllerState();
}

class _DisposesControllerState extends State<DisposesController> {
  @override
  void dispose() {
    widget.controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
