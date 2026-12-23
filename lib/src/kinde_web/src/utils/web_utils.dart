import 'package:web/web.dart';

abstract class WebUtils {
  const WebUtils._();

  static void openPage(String url) => window.location.assign(url);

  static void replacePage(String url) => window.location.replace(url);

  static String? get getCurrentUrl => window.location.href;

  static String? get getOriginUrl => window.location.origin;

  /// Changes the address bar without loading a page or adding a history
  /// entry. The history state is kept, because Flutter's router stores its
  /// own data there.
  static void replaceUrl(String url) =>
      window.history.replaceState(window.history.state, '', url);

  static String get temporaryDirectory =>
      window.localStorage.getItem('temporary_directory') ?? "";

  static String? getSessionItem(String key) =>
      window.sessionStorage.getItem(key);

  static void setSessionItem(String key, String value) =>
      window.sessionStorage.setItem(key, value);

  static void removeSessionItem(String key) =>
      window.sessionStorage.removeItem(key);
}
