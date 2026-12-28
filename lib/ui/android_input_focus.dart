import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Не восстанавливаем клавиатуру поверх экрана при возврате из другого
/// приложения. Краткая потеря активности (например, шторка) фокус не снимает.
class AndroidInputFocus extends FocusNode {
  AndroidInputFocus() {
    if (defaultTargetPlatform == TargetPlatform.android) {
      _listener = AppLifecycleListener(
        onHide: () {
          if (hasFocus) unfocus();
        },
      );
    }
  }

  AppLifecycleListener? _listener;

  @override
  void dispose() {
    _listener?.dispose();
    super.dispose();
  }
}
