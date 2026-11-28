import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pear_messaging/core/widgets/disposes_controller.dart';

void main() {
  testWidgets(
      'controller survives the close animation and is disposed on unmount',
      (tester) async {
    await tester.pumpWidget(const GetMaterialApp(home: Scaffold()));

    final controller = TextEditingController(text: 'Wajid');
    var disposed = false;
    controller.addListener(() {});
    final future = Get.bottomSheet<void>(
      DisposesController(
        controller: controller,
        child: Material(child: TextField(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);

    Get.back();
    await future;
    // Sheet future resolved but exit transition still running — the
    // TextField must still be usable (no "used after disposed" assertion).
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.byType(TextField), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    try {
      controller.addListener(() {});
    } catch (_) {
      disposed = true;
    }
    expect(disposed, isTrue);
  });
}
