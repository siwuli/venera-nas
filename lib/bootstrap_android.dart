import 'package:file_selector_android/file_selector_android.dart';
import 'package:local_auth_android/local_auth_android.dart';
import 'package:path_provider_android/path_provider_android.dart';
import 'package:url_launcher_android/url_launcher_android.dart';
import 'package:flutter_inappwebview_android/flutter_inappwebview_android.dart';
import 'main.dart' as app;

void main(List<String> args) {
  PathProviderAndroid.registerWith();
  FileSelectorAndroid.registerWith();
  LocalAuthAndroid.registerWith();
  UrlLauncherAndroid.registerWith();
  AndroidInAppWebViewPlatform.registerWith();
  app.main(args);
}
