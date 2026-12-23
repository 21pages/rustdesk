import 'dart:convert';

import 'package:flutter/services.dart';

import '../utils/multi_window_manager.dart';

const _channel = MethodChannel('org.rustdesk.rustdesk/port_forward');

void applyPortForwardCommand(String payload) {
  final params = jsonDecode(payload) as Map<String, dynamic>;
  params['type'] = WindowType.PortForward.index;
  params['isRDP'] = false;
  rustDeskWinManager.applyPortForwardCommand(params);
}

Future<void> listenForPortForwardCommands() async {
  _channel.setMethodCallHandler((call) async {
    if (call.method == 'command') {
      applyPortForwardCommand(call.arguments as String);
    }
  });
  // A channel with no Dart listener only buffers one message. Refuse early
  // invocations until the main window can accept every submitted command.
  await _channel.invokeMethod<void>('listen');
}
