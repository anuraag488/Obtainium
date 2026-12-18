import 'package:easy_localization/easy_localization.dart';
import 'package:obtainium/core/logging/app_logger.dart';
import 'package:obtainium/custom_errors.dart';
import 'package:obtainium/installers/installer.dart';
import 'package:obtainium/installers/install_utils.dart';
import 'package:obtainium/providers/external_install_bridge.dart';
import 'package:obtainium/providers/source_provider.dart';
import 'package:silent_bridge_installer/silent_bridge_installer.dart';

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

/// Short-lived cache window for bridge health pings during multi-app update checks.
const Duration _pingCacheTtl = Duration(seconds: 10);

/// Installs by handing the downloaded file to a user-chosen installer app.
///
/// When `externalInstallerSilentBridge` is enabled and the
/// target installer exposes the bound IPC service
/// (`anu.autotcpip.action.BIND_SILENT_INSTALLER`), installs run headlessly
/// without launching an Activity (working in background WorkManager updates
/// without SYSTEM_ALERT_WINDOW). Otherwise, the native bridge launches the
/// installer Activity with `Intent.EXTRA_RETURN_RESULT`.
class ExternalInstaller extends Installer {
  static String? _cachedPingPkg;
  static DateTime? _cachedPingAt;
  static SilentBridgePingResult? _cachedPingResult;

  ExternalInstaller(super.settingsProvider);

  @override
  String get modeKey => 'external';

  @override
  bool get wantsContainerHandoff => true;

  Future<SilentBridgePingResult> _getBasePing(String targetPackage) async {
    final now = DateTime.now();
    if (_cachedPingPkg == targetPackage &&
        _cachedPingResult != null &&
        _cachedPingAt != null &&
        now.difference(_cachedPingAt!) < _pingCacheTtl) {
      return _cachedPingResult!;
    }
    final fresh = await SilentBridgeInstaller.ping(packageName: targetPackage);
    _cachedPingPkg = targetPackage;
    _cachedPingAt = now;
    _cachedPingResult = fresh;
    return fresh;
  }

  @override
  Future<bool> canInstallSilently(App app) async {
    final targetPackage = settingsProvider.externalInstallerPackage;
    if (!settingsProvider.externalInstallerSilentBridge ||
        targetPackage == null) {
      AppLogger.info(
        'App will not be installed silently: the external installer always requires user interaction: ${app.id}',
      );
      return false;
    }

    var ping = await _getBasePing(targetPackage);
    if (!ping.available) {
      AppLogger.info(
        'App will not be installed silently: $targetPackage does not expose silent IPC bridge: ${app.id}',
      );
      return false;
    }
    if (!ping.enabled) {
      AppLogger.info(
        'App will not be installed silently: silent IPC bridge is disabled in $targetPackage: ${app.id}',
      );
      return false;
    }
    if (!ping.callerAllowed && ping.allowlistRestricted) {
      // Obtainium itself is not in Skip UI selected packages; check if this specific target app is.
      ping = await SilentBridgeInstaller.ping(
        packageName: targetPackage,
        targetAppPackage: app.id,
      );
    }
    if (!ping.callerAllowed) {
      AppLogger.info(
        'App will not be installed silently: caller/target not allowed by $targetPackage Skip UI allowlist: ${app.id}',
      );
      return false;
    }
    if (!ping.adbPortOpen && !ping.adbPaired) {
      AppLogger.info(
        'App will not be installed silently: $targetPackage has no local ADB ready (port5555=${ping.adbPortOpen}, paired=${ping.adbPaired}): ${app.id}',
      );
      return false;
    }
    return true;
  }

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

    if (settingsProvider.externalInstallerSilentBridge) {
      AppLogger.info(
        'Silent IPC bridge ($targetPackage) is handling $appId (${apkFilePaths.length} file(s)).',
      );
      final bridgeResult = await SilentBridgeInstaller.install(
        apkFilePaths,
        packageName: targetPackage,
      );
      if (bridgeResult.bridgeBound) {
        if (bridgeResult.success || bridgeResult.selfUpdateDetached) {
          final verified = await waitForPackageInstall(
            appId,
            baseline,
            attempts: _confirmAttempts,
          );
          if (!verified) {
            AppLogger.warn(
              'Silent IPC bridge reported success for $appId but package state did not change.',
            );
          }
          return verified ? InstallResult.success() : InstallResult.cancelled();
        }
        if (bridgeResult.awaitingUserAction) {
          AppLogger.info(
            'Silent IPC bridge for $appId is awaiting user confirmation.',
          );
          return InstallResult.cancelled();
        }
        final errMsg = bridgeResult.message.isNotEmpty
            ? bridgeResult.message
            : 'Silent IPC bridge failed (status ${bridgeResult.statusCode}).';
        AppLogger.warn('Silent IPC bridge failed for $appId: $errMsg');
        throw ObtainiumError(errMsg);
      }
      AppLogger.warn(
        'Silent IPC bridge could not bind to $targetPackage for $appId: ${bridgeResult.message}',
      );
      throw ObtainiumError(
        bridgeResult.message.isNotEmpty
            ? bridgeResult.message
            : 'Could not bind to silent IPC bridge on $targetPackage.',
      );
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
