import 'package:flutter_hbb/desktop/pages/server_page.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';

class _Binding extends Fake implements RustdeskImpl {
  double clickAgeMs = 0;

  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';

  @override
  Future<void> cmCheckClickTime({required int connId, dynamic hint}) async {}

  @override
  Future<double> cmGetClickTime({dynamic hint}) async => clickAgeMs;
}

void main() {
  testWidgets('CM ignores a click near remote input and accepts a later click',
      (tester) async {
    final binding = _Binding();
    platformFFI.setBindingForTesting(binding);
    var accepted = 0;
    Future<void> click() async {
      checkClickTime(1, () => accepted++);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
    }

    await click();
    expect(accepted, 0);
    binding.clickAgeMs = 60000;
    await click();
    expect(accepted, 1);
  });
}
