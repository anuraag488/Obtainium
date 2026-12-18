import 'package:flutter/services.dart';

class SilentBridgeStatus {
  static const int success = 0;
  static const int error = 1;
  static const int pendingUserAction = 2;
  static const int notAllowed = 3;
  static const int adbUnavailable = 4;
}

class SilentBridgePingResult {
  final bool available;
  final int protocolVersion;
  final bool enabled;
  final bool callerAllowed;
  final bool allowlistRestricted;
  final bool adbPortOpen;
  final bool adbPaired;
  final String callerPackage;

  const SilentBridgePingResult({
    required this.available,
    required this.protocolVersion,
    required this.enabled,
    required this.callerAllowed,
    required this.allowlistRestricted,
    required this.adbPortOpen,
    required this.adbPaired,
    this.callerPackage = '',
  });

  factory SilentBridgePingResult.unavailable() => const SilentBridgePingResult(
    available: false,
    protocolVersion: 0,
    enabled: false,
    callerAllowed: false,
    allowlistRestricted: false,
    adbPortOpen: false,
    adbPaired: false,
  );
}

class SilentBridgeInstallResult {
  final bool bridgeBound;
  final bool success;
  final int statusCode;
  final String? packageName;
  final String message;
  final bool usedFallback;
  final bool awaitingUserAction;
  final bool selfUpdateDetached;

  const SilentBridgeInstallResult({
    required this.bridgeBound,
    required this.success,
    required this.statusCode,
    required this.packageName,
    required this.message,
    required this.usedFallback,
    required this.awaitingUserAction,
    required this.selfUpdateDetached,
  });
}

class SilentBridgeInstaller {
  static const MethodChannel _channel = MethodChannel(
    'dev.imranr.obtainium/silent_bridge_install',
  );

  static Future<SilentBridgePingResult> ping({
    required String packageName,
    String? targetAppPackage,
  }) async {
    try {
      final args = <String, dynamic>{'packageName': packageName};
      if (targetAppPackage != null && targetAppPackage.isNotEmpty) {
        args['targetAppPackage'] = targetAppPackage;
      }
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'pingBridge',
        args,
      );
      if (res == null) {
        return SilentBridgePingResult.unavailable();
      }
      return SilentBridgePingResult(
        available: res['available'] == true,
        protocolVersion: (res['protocolVersion'] as num?)?.toInt() ?? 0,
        enabled: res['enabled'] == true,
        callerAllowed: res['callerAllowed'] == true,
        allowlistRestricted: res['allowlistRestricted'] == true,
        adbPortOpen: res['adbPortOpen'] == true,
        adbPaired: res['adbPaired'] == true,
        callerPackage: (res['callerPackage'] as String?) ?? '',
      );
    } on PlatformException {
      return SilentBridgePingResult.unavailable();
    } on MissingPluginException {
      return SilentBridgePingResult.unavailable();
    }
  }

  static Future<SilentBridgeInstallResult> install(
    List<String> filePaths, {
    required String packageName,
    bool? showNotifications,
    bool? allowSessionFallback,
  }) async {
    try {
      final args = <String, dynamic>{
        'packageName': packageName,
        'filePaths': filePaths,
      };
      if (showNotifications != null) {
        args['showNotifications'] = showNotifications;
      }
      if (allowSessionFallback != null) {
        args['allowSessionFallback'] = allowSessionFallback;
      }
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'installViaBridge',
        args,
      );
      if (res == null) {
        return const SilentBridgeInstallResult(
          bridgeBound: false,
          success: false,
          statusCode: SilentBridgeStatus.error,
          packageName: null,
          message: 'No reply from silent installer bridge.',
          usedFallback: false,
          awaitingUserAction: false,
          selfUpdateDetached: false,
        );
      }
      return SilentBridgeInstallResult(
        bridgeBound: res['bridgeBound'] == true,
        success: res['success'] == true,
        statusCode:
            (res['statusCode'] as num?)?.toInt() ?? SilentBridgeStatus.error,
        packageName: res['packageName'] as String?,
        message: (res['message'] as String?) ?? '',
        usedFallback: res['usedFallback'] == true,
        awaitingUserAction: res['awaitingUserAction'] == true,
        selfUpdateDetached: res['selfUpdateDetached'] == true,
      );
    } on PlatformException catch (e) {
      return SilentBridgeInstallResult(
        bridgeBound: false,
        success: false,
        statusCode: SilentBridgeStatus.error,
        packageName: null,
        message: e.message ?? e.code,
        usedFallback: false,
        awaitingUserAction: false,
        selfUpdateDetached: false,
      );
    } on MissingPluginException {
      return const SilentBridgeInstallResult(
        bridgeBound: false,
        success: false,
        statusCode: SilentBridgeStatus.error,
        packageName: null,
        message: 'Silent bridge plugin not registered.',
        usedFallback: false,
        awaitingUserAction: false,
        selfUpdateDetached: false,
      );
    }
  }
}
