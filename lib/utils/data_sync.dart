import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:venera/foundation/source_sync.dart';
import 'package:venera/components/components.dart';
import 'package:venera/components/window_frame.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/favorites.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/network/app_dio.dart';
import 'package:venera/utils/data.dart';
import 'package:venera/foundation/sync_backup.dart';
import 'package:webdav_client/webdav_client.dart' hide File;
import 'package:venera/utils/translations.dart';

import 'io.dart';

class DataSync with ChangeNotifier {
  // A CLI command runs one explicit operation and has no window or lifecycle.
  static bool headless = false;

  DataSync._() {
    if (headless) return;
    if (isEnabled) {
      downloadData();
    }
    LocalFavoritesManager().addListener(onDataChanged);
    ComicSourceManager().contentRevision.addListener(onDataChanged);
    if (App.isDesktop) {
      Future.delayed(const Duration(seconds: 1), () {
        var controller = WindowFrame.of(App.rootContext);
        controller.addCloseListener(_handleWindowClose);
      });
    }
  }

  final _clock = Stopwatch()..start();
  final _sourceSchedule = SourceSyncSchedule();
  Timer? _sourceTimer;

  void onSourceDataChanged() {
    if (!isEnabled) return;
    _sourceTimer?.cancel();
    _sourceTimer = Timer(_sourceSchedule.changed(_clock.elapsed), _flushSourceData);
  }

  void _flushSourceData() {
    _sourceTimer = null;
    if (!isEnabled) return;
    if (isDownloading || isUploading || _haveWaitingTask) {
      _sourceTimer = Timer(const Duration(seconds: 10), _flushSourceData);
      return;
    }
    uploadData();
  }

  void onDataChanged() {
    if (isEnabled) {
      uploadData();
    }
  }

  bool _handleWindowClose() {
    if (_isUploading) {
      _showWindowCloseDialog();
      return false;
    }
    return true;
  }

  void _showWindowCloseDialog() async {
    showLoadingDialog(
      App.rootContext,
      cancelButtonText: "Shut Down".tl,
      onCancel: () => exit(0),
      barrierDismissible: false,
      message: "Uploading data...".tl,
    );
    while (_isUploading) {
      await Future.delayed(const Duration(milliseconds: 50));
    }
    exit(0);
  }

  static DataSync? instance;

  factory DataSync() => instance ?? (instance = DataSync._());

  bool _isDownloading = false;

  bool get isDownloading => _isDownloading;

  bool _isUploading = false;

  bool get isUploading => _isUploading;

  bool _haveWaitingTask = false;

  String? _lastError;

  String? get lastError => _lastError;

  bool get isEnabled {
    if (headless) return false;
    var config = appdata.settings['webdav'];
    var autoSync = appdata.implicitData['webdavAutoSync'] ?? false;
    return autoSync && config is List && config.isNotEmpty;
  }

  List<String>? _validateConfig() {
    var config = appdata.settings['webdav'];
    if (config is! List) {
      return null;
    }
    if (config.isEmpty) {
      return [];
    }
    if (config.length != 3 || config.whereType<String>().length != 3) {
      return null;
    }
    return List.from(config);
  }

  Future<Res<bool>> uploadData({bool manual = false}) async {
    if (isDownloading) return const Res(true);
    if (_haveWaitingTask) return const Res(true);
    while (isUploading) {
      _haveWaitingTask = true;
      await Future.delayed(const Duration(milliseconds: 100));
    }
    _haveWaitingTask = false;
    _sourceTimer?.cancel();
    _sourceTimer = null;
    _sourceSchedule.backupStarted(_clock.elapsed);
    _isUploading = true;
    _lastError = null;
    notifyListeners();
    try {
      var config = _validateConfig();
      if (config == null) {
        _lastError = 'Invalid WebDAV configuration';
        return const Res.error('Invalid WebDAV configuration');
      }
      if (config.isEmpty) {
        _lastError = 'WebDAV is not configured';
        return const Res.error('WebDAV is not configured');
      }
      String url = config[0];
      String user = config[1];
      String pass = config[2];

      var client = newClient(
        url,
        user: user,
        password: pass,
        adapter: RHttpAdapter(),
      );

      try {
        final entries = await client.readDir('/');
        await publishBackup(
          existing: syncBackups(
            entries.where((e) => e.isDir != true).map((e) => e.name),
          ),
          day:
              DateTime.now().millisecondsSinceEpoch ~/
              Duration.millisecondsPerDay,
          current: appdata.settings['dataVersion'],
          manual: manual,
          upload: (name, version) async {
            final data = await exportAppData(syncVersion: version);
            try {
              await client.write(name, await data.readAsBytes());
              appdata.settings['dataVersion'] = version;
              await appdata.saveData(false);
            } finally {
              await data.deleteIgnoreError();
            }
          },
          remove: (name) async {
            try {
              await client.remove(name);
            } catch (e) {
              Log.warning('Upload Data', 'Could not remove old backup: $e');
            }
          },
        );
        Log.info("Upload Data", "Data uploaded successfully");
        return const Res(true);
      } catch (e, s) {
        Log.error("Upload Data", e, s);
        _lastError = e.toString();
        return Res.error(e.toString());
      }
    } finally {
      _isUploading = false;
      notifyListeners();
    }
  }

  Future<Res<bool>> downloadData() async {
    if (_haveWaitingTask) return const Res(true);
    while (isDownloading || isUploading) {
      _haveWaitingTask = true;
      await Future.delayed(const Duration(milliseconds: 100));
    }
    _haveWaitingTask = false;
    _isDownloading = true;
    _lastError = null;
    notifyListeners();
    try {
      var config = _validateConfig();
      if (config == null) {
        _lastError = 'Invalid WebDAV configuration';
        return const Res.error('Invalid WebDAV configuration');
      }
      if (config.isEmpty) {
        _lastError = 'WebDAV is not configured';
        return const Res.error('WebDAV is not configured');
      }
      String url = config[0];
      String user = config[1];
      String pass = config[2];

      var client = newClient(
        url,
        user: user,
        password: pass,
        adapter: RHttpAdapter(),
      );

      try {
        final entries = await client.readDir('/');
        final file = syncBackups(
          entries.where((e) => e.isDir != true).map((e) => e.name),
        ).firstOrNull;
        if (file == null) {
          throw 'No data file found';
        }
        if (file.version <= appdata.settings['dataVersion']) {
          Log.info("Data Sync", 'No new data to download');
          return const Res(true);
        }
        Log.info("Data Sync", "Downloading data from WebDAV server");
        final dir = await Directory(App.cachePath).createTemp('venera-sync-');
        try {
          final localFile = File(FilePath.join(dir.path, 'download.venera'));
          await client.read2File(file.name, localFile.path);
          await importAppData(localFile, true);
          _sourceTimer?.cancel();
          _sourceTimer = null;
        } finally {
          await dir.deleteIgnoreError(recursive: true);
        }
        Log.info("Data Sync", "Data downloaded successfully");
        return const Res(true);
      } catch (e, s) {
        Log.error("Data Sync", e, s);
        _lastError = e.toString();
        return Res.error(e.toString());
      }
    } finally {
      _isDownloading = false;
      notifyListeners();
    }
  }
}
