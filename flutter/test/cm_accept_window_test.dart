import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/server_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_test/flutter_test.dart' hide isMacOS;

class _Binding extends Fake implements RustdeskImpl {
  String hideDisconnect = '';

  @override
  String mainGetAppNameSync({dynamic hint}) => 'RustDesk';

  @override
  String mainGetPeerSync({required String id, dynamic hint}) => '{"info":{}}';

  @override
  bool isDisableAb({dynamic hint}) => true;

  @override
  bool isDisableGroupPanel({dynamic hint}) => true;

  @override
  String mainGetBuildinOption({required String key, dynamic hint}) =>
      key == kOptionHideDisconnectButtonInAcceptWindow ? hideDisconnect : '';

  @override
  bool cmCanElevate({dynamic hint}) => false;

  @override
  bool isIncomingOnly({dynamic hint}) => false;

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  String mainGetPeerOptionSync(
          {required String id, required String key, dynamic hint}) =>
      '';
}

void main() {
  testWidgets(
      'Accept window hides the disconnect and title-bar close controls on request',
      (tester) async {
    final binding = _Binding();
    platformFFI.setBindingForTesting(binding);
    isTest = true;
    addTearDown(() => isTest = false);
    await initGlobalFFI();
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('window_manager'),
        (call) async => call.method == 'isMaximized' ? false : null);
    final client =
        Client(1, true, true, false, 'Alice', 'test', false, false, false);
    Future<void> showWindow() => tester.pumpWidget(MaterialApp(
        theme: MyTheme.lightTheme, home: DesktopServerPage(key: UniqueKey())));
    await showWindow();
    expect(find.byIcon(IconFont.close), findsOneWidget);
    binding.hideDisconnect = 'Y';
    await showWindow();
    expect(find.byIcon(IconFont.close), findsNothing);
    gFFI.serverModel.clients.add(client);
    gFFI.serverModel.tabController.state.value.tabs.add(TabInfo(
        key: '1',
        label: client.name,
        closable: false,
        page: buildConnectionCard(client)));
    binding.hideDisconnect = '';
    await showWindow();
    expect(find.text('Disconnect'), findsOneWidget);
    if (!isMacOS) expect(find.byIcon(IconFont.close), findsOneWidget);
    binding.hideDisconnect = 'Y';
    await showWindow();
    expect(find.text('Disconnect'), findsNothing);
    expect(find.byIcon(IconFont.close), findsNothing);
    client.authorized = false;
    await showWindow();
    expect(find.text('Accept'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);
    client.authorized = true;
    client.disconnected = true;
    await showWindow();
    expect(find.text('Close'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}
