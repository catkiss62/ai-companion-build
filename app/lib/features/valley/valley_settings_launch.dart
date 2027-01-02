import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// A user-initiated visit from Valley may open settings above the current page.
/// No deep link arguments, grant updates, background reads or popped routes.
class ValleySettingsLaunch {
  ValleySettingsLaunch(this._builder);
  final WidgetBuilder _builder;
  static const _channel = MethodChannel('ai_companion/task_navigation');
  MaterialPageRoute<void>? _page;

  Future<void> consume(BuildContext context) async {
    try {
      if (await _channel.invokeMethod<bool>('consumeValleySettings') != true) {
        return;
      }
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
    if (!context.mounted || _page?.isCurrent == true) return;
    final route = _page = MaterialPageRoute<void>(builder: _builder);
    await Navigator.of(context, rootNavigator: true).push(route);
    if (identical(_page, route)) _page = null;
  }
}
