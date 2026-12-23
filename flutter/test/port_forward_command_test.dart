import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:flutter_test/flutter_test.dart';

class _Binding extends Fake implements RustdeskImpl {
  @override
  String mainGetPeerSync({required String id, dynamic hint}) => '{"info":{}}';

  @override
  String mainGetPeerOptionSync(
          {required String id, required String key, dynamic hint}) =>
      '';
  @override
  String mainGetAppNameSync({dynamic hint}) => 'RustDesk';
}

void main() {
  testWidgets(
      'a second mapping and its removal go to the open forwarding window',
      (tester) async {
    platformFFI.setBindingForTesting(_Binding());
    final created = <dynamic>[];
    final updated = <dynamic>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('mixin.one/flutter_multi_window'), (call) async {
      if (call.method == 'createWindow') {
        created.add(jsonDecode(call.arguments)['rule']);
        return 7;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(
        const MethodChannel('mixin.one/flutter_multi_window_channel'),
        (call) async {
      if (call.method == kWindowEventNewPortForward &&
          call.arguments['targetWindowId'] == 7) {
        updated.add(jsonDecode(call.arguments['arguments'])['rule']);
      }
      return null;
    });
    final manager = RustDeskMultiWindowManager.instance;
    addTearDown(() => manager.clearWindowType(WindowType.PortForward));
    Future<void> submit(Map<String, dynamic> rule) =>
        manager.applyPortForwardCommand({
          'type': WindowType.PortForward.index,
          'id': '123456789',
          'isRDP': false,
          'rule': rule,
        });
    await submit({'localPort': 50002});
    expect(created, isEmpty);
    await Future.wait([
      submit({'localPort': 50001, 'remoteHost': 'server1', 'remotePort': 3389}),
      submit({'localPort': 50002, 'remoteHost': 'server2', 'remotePort': 22}),
      submit({'localPort': 50002}),
    ]);
    expect(created, [
      {'localPort': 50001, 'remoteHost': 'server1', 'remotePort': 3389}
    ]);
    expect(updated, [
      {'localPort': 50002, 'remoteHost': 'server2', 'remotePort': 22},
      {'localPort': 50002}
    ]);
  });
}
