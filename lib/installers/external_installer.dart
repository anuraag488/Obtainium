import 'package:android_intent_plus/android_intent.dart';
import 'package:android_intent_plus/flag.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/services.dart';
import 'package:obtainium/core/logging/app_logger.dart';
import 'package:obtainium/custom_errors.dart';
import 'package:obtainium/installers/installer.dart';
import 'package:obtainium/installers/install_utils.dart';
import 'package:obtainium/providers/external_install_bridge.dart';
import 'package:obtainium/providers/settings_provider.dart' show obtainiumId;
import 'package:obtainium/providers/source_provider.dart';

const String _apkMime = 'application/vnd.android.package-archive';
const String _bundleMime = 'application/zip';
const String _tarMime = 'application/x-tar';
const String _gzipMime = 'application/gzip';

bool _isTarballPath(String lowerPath) =>
    lowerPath.endsWith('.tar.gz') ||
    lowerPath.endsWith('.tgz') ||
    lowerPath.endsWith('.tar.bz2') ||
    lowerPath.endsWith('.tar.xz');

/// Confirmation window (at 500ms intervals) after the native side reports an
/// install, before treating the package state as not updated.
const int _confirmAttempts = 60;

/// Single confirmation check for inconclusive outcomes (cancel/timeout), to
/// catch a background install that committed at the last moment.
const int _singleCheckAttempts = 2;

/// Installs by handing the downloaded file to a user-chosen installer app.
///
/// The native bridge launches the installer with
/// `Intent.EXTRA_RETURN_RESULT` and watches for the installer's own result, a
/// package-change broadcast, or a timeout, so the outcome is authoritative
/// instead of being inferred from app-lifecycle events. The package state is
/// still verified before reporting success.
class ExternalInstaller extends Installer {
  ExternalInstaller(super.settingsProvider);

  @override
  String get modeKey => 'external';

  @override
  bool get wantsContainerHandoff => true;

  // Assumes the chosen installer installs without asking.
  @override
  Future<bool> canInstallSilently(App app) async => true;

  @override
  Future<bool> checkPermission() async =>
      settingsProvider.externalInstallerPackage != null;

  @override
  Future<void> ensurePermission() async {
    if (settingsProvider.externalInstallerPackage == null) {
      throw ObtainiumError(tr('externalInstallerRequired'));
    }
  }

  @override
  Future<InstallResult> installApk(
    List<String> apkFilePaths, {
    required String appId,
    Map<String, dynamic> installOptions = const {},
  }) async {
    final targetPackage = settingsProvider.externalInstallerPackage;
    if (targetPackage == null || apkFilePaths.isEmpty) {
      throw ObtainiumError(tr('externalInstallerRequired'));
    }

    final baseline = await captureInstallBaseline(appId);

    // The bridge is registered by MainActivity only, so it is missing in the
    // WorkManager isolate.
    try {
      await ExternalInstallerBridge.instance.contentUriForFile(
        apkFilePaths.first,
      );
    } on MissingPluginException {
      return _installInBackground(apkFilePaths.first, appId, baseline);
    }

    late ExternalInstallResult lastResult;
    var reportedInstalled = false;
    for (final filePath in apkFilePaths) {
      final contentUri = await ExternalInstallerBridge.instance
          .contentUriForFile(filePath);
      if (contentUri == null) {
        throw ObtainiumError(tr('badDownload'));
      }
      AppLogger.info(
        'External installer $targetPackage is handling $appId; awaiting its result.',
      );
      lastResult = await ExternalInstallerBridge.instance.launchInstallIntent(
        uri: contentUri,
        type: _mimeForPath(filePath),
        package: targetPackage,
        activity: settingsProvider.externalInstallerComponent,
        expectedPackageName: appId,
      );
      if (lastResult.installed) {
        reportedInstalled = true;
        break;
      }
    }

    if (lastResult.errorCode != null) {
      AppLogger.warn(
        'External installer reported failure for $appId (code ${lastResult.errorCode}).',
      );
    }

    // Trust but verify: the installer's report (or the hard timeout) is only
    // conclusive once the package manager reflects the change.
    final verified = await waitForPackageInstall(
      appId,
      baseline,
      attempts: reportedInstalled ? _confirmAttempts : _singleCheckAttempts,
    );
    if (reportedInstalled && !verified) {
      AppLogger.warn(
        'External installer reported success for $appId but the package state did not change.',
      );
    } else if (!reportedInstalled && verified) {
      AppLogger.info(
        'External install for $appId was confirmed by the package state after an inconclusive result.',
      );
    }
    return verified ? InstallResult.success() : InstallResult.cancelled();
  }

  /// Starts the installer without an Activity, then watches the package state.
  Future<InstallResult> _installInBackground(
    String path,
    String appId,
    InstallBaseline baseline,
  ) async {
    final uri = _fileProviderUri(path);
    if (uri == null) throw ObtainiumError(tr('badDownload'));
    AppLogger.info('Background handoff to external installer: $appId');
    await AndroidIntent(
      action: 'android.intent.action.VIEW',
      data: uri,
      type: _mimeForPath(path),
      package: settingsProvider.externalInstallerPackage,
      componentName: settingsProvider.externalInstallerComponent,
      flags: <int>[
        Flag.FLAG_ACTIVITY_NEW_TASK,
        Flag.FLAG_GRANT_READ_URI_PERMISSION,
      ],
    ).launch();
    // Up to 2 minutes (240 checks, 500ms apart).
    final verified = await waitForPackageInstall(
      appId,
      baseline,
      attempts: 240,
    );
    if (!verified) {
      AppLogger.warn('Background external install not confirmed: $appId');
    }
    return verified ? InstallResult.success() : InstallResult.cancelled();
  }

  /// Matches the `files_root` entry in res/xml/file_paths.xml.
  String? _fileProviderUri(String path) {
    final match = RegExp(
      r'^/storage/emulated/\d+/Android/data/dev\.imranr\.obtainium/(.+)$',
    ).firstMatch(path);
    if (match == null) return null;
    return Uri(
      scheme: 'content',
      host: obtainiumId,
      pathSegments: ['files_root', ...match[1]!.split('/')],
    ).toString();
  }

  String _mimeForPath(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.xapk') ||
        lower.endsWith('.apkm') ||
        lower.endsWith('.apks') ||
        lower.endsWith('.zip')) {
      return _bundleMime;
    }
    if (_isTarballPath(lower)) {
      return lower.endsWith('.tgz') || lower.endsWith('.tar.gz')
          ? _gzipMime
          : _tarMime;
    }
    return _apkMime;
  }
}
