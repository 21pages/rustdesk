import 'dart:convert';

import 'package:flutter/services.dart';

import '../common.dart';
import '../utils/multi_window_manager.dart';

const _channel = MethodChannel('org.rustdesk.rustdesk/port_forward');

/// Returns the window arguments for a local rule command, or null for the
/// ordinary "open port forwarding" command.
Map<String, dynamic>? parsePortForwardCommand(List<String> args) {
  if (args.isEmpty || args.first != '--port-forward') return null;
  final options = <String, String>{};
  bool relay = false, requestApproval = false;
  bool invalid = false;
  for (var i = 2; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--relay') {
      relay = true;
    } else if (arg == '--request-approval') {
      requestApproval = true;
    } else if (['--local-port', '--remote', '--remove', '--password']
        .contains(arg)) {
      if (options.containsKey(arg) || i + 1 == args.length) invalid = true;
      options[arg] = ++i < args.length ? args[i] : '';
    } else {
      invalid = true;
    }
  }
  if (!options.keys.any((key) => key != '--password')) return null;
  if (invalid || args[1].isEmpty || args[1].startsWith('--')) {
    throw const FormatException('Invalid format');
  }
  int port(String? value) {
    final n = int.tryParse(value ?? '', radix: 10);
    if (n == null || n < 1 || n > 65535) {
      throw const FormatException('Invalid port');
    }
    return n;
  }

  final remove = options.containsKey('--remove');
  final rule = <String, dynamic>{};
  if (remove) {
    if (options.containsKey('--remote') ||
        options.containsKey('--local-port')) {
      throw const FormatException('Invalid format');
    }
    rule['localPort'] = port(options['--remove']);
  } else {
    rule['localPort'] = port(options['--local-port']);
    final remote = options['--remote'] ?? '';
    final match =
        RegExp(r'^([^\s:/?#@\[\]]+|\[[^\]]+\]):([0-9]+)$').firstMatch(remote);
    if (match == null) throw const FormatException('Invalid format');
    final host = match[1]!;
    if (host.startsWith('[')) {
      Uri.parseIPv6Address(host.substring(1, host.length - 1));
    }
    rule['remoteHost'] = host;
    rule['remotePort'] = port(match[2]);
  }
  return {
    'type': WindowType.PortForward.index,
    'id': args[1],
    'isRDP': false,
    'forceRelay': relay,
    'password': requestApproval ? null : options['--password'],
    'loginMethod': requestApproval ? 'request-approval' : '',
    'rule': rule,
  };
}

bool handlePortForwardCommand(List<String> args) {
  try {
    final params = parsePortForwardCommand(args);
    if (params == null) return false;
    rustDeskWinManager.applyPortForwardCommand(params);
  } on FormatException catch (e) {
    showToast(translate(e.message));
  }
  return true;
}

Future<void> listenForPortForwardCommands() async {
  _channel.setMethodCallHandler((call) async {
    if (call.method == 'command') {
      final args = (jsonDecode(call.arguments) as List).cast<String>();
      handlePortForwardCommand(args);
    }
  });
  // A channel with no Dart listener only buffers one message. Refuse early
  // invocations until the main window can accept every submitted command.
  await _channel.invokeMethod<void>('listen');
}
