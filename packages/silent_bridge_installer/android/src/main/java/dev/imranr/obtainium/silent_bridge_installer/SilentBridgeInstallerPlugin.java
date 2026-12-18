package dev.imranr.obtainium.silent_bridge_installer;

import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.ServiceConnection;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.Looper;
import android.os.Message;
import android.os.Messenger;
import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.core.content.FileProvider;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import java.io.File;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;

public class SilentBridgeInstallerPlugin
        implements FlutterPlugin, MethodChannel.MethodCallHandler {

    private static final String CHANNEL_NAME =
            "dev.imranr.obtainium/silent_bridge_install";
    private static final String ACTION_BIND_SILENT_INSTALLER =
            "anu.autotcpip.action.BIND_SILENT_INSTALLER";
    private static final String DEFAULT_BRIDGE_PACKAGE = "anu.autotcpip";

    private static final int MSG_PING = 1;
    private static final int MSG_PONG = 2;
    private static final int MSG_INSTALL = 10;
    private static final int MSG_INSTALL_RESULT = 12;

    private static final int STATUS_ERROR = 1;

    private Context appContext;
    private MethodChannel channel;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private ExecutorService ioExecutor;

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        appContext = binding.getApplicationContext();
        ioExecutor = Executors.newFixedThreadPool(2);
        channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL_NAME);
        channel.setMethodCallHandler(this);
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        if (channel != null) {
            channel.setMethodCallHandler(null);
            channel = null;
        }
        if (ioExecutor != null) {
            // Graceful shutdown so an in-flight install bind finishes cleanly
            ioExecutor.shutdown();
            ioExecutor = null;
        }
    }

    @Override
    public void onMethodCall(
            @NonNull MethodCall call,
            @NonNull MethodChannel.Result result
    ) {
        final ExecutorService exec = ioExecutor;
        if (exec == null || appContext == null) {
            result.error("DETACHED", "SilentBridgeInstallerPlugin is detached.", null);
            return;
        }
        if ("pingBridge".equals(call.method)) {
            final String pkgArg = call.argument("packageName");
            final String targetPkg =
                    (pkgArg != null && !pkgArg.isEmpty()) ? pkgArg : DEFAULT_BRIDGE_PACKAGE;
            final String targetAppPkg = call.argument("targetAppPackage");
            exec.execute(() -> {
                final Map<String, Object> response = performPing(targetPkg, targetAppPkg);
                mainHandler.post(() -> result.success(response));
            });
        } else if ("installViaBridge".equals(call.method)) {
            final String pkgArg = call.argument("packageName");
            final String targetPkg =
                    (pkgArg != null && !pkgArg.isEmpty()) ? pkgArg : DEFAULT_BRIDGE_PACKAGE;
            final List<String> filePaths = call.argument("filePaths");
            final Boolean showNotifs = call.argument("showNotifications");
            final Boolean allowFallback = call.argument("allowSessionFallback");
            exec.execute(() -> {
                final Map<String, Object> response =
                        performInstall(targetPkg, filePaths, showNotifs, allowFallback);
                mainHandler.post(() -> result.success(response));
            });
        } else {
            result.notImplemented();
        }
    }

    private Map<String, Object> performPing(String targetPkg, @Nullable String targetAppPkg) {
        final Bundle req = new Bundle();
        if (targetAppPkg != null && !targetAppPkg.isEmpty()) {
            req.putString("target_package", targetAppPkg);
        }
        final Bundle reply = sendAndAwait(
                targetPkg,
                MSG_PING,
                MSG_PONG,
                req,
                10L
        );
        final Map<String, Object> out = new HashMap<>();
        if (reply == null) {
            out.put("available", false);
            out.put("protocolVersion", 0);
            out.put("enabled", false);
            out.put("callerAllowed", false);
            out.put("allowlistRestricted", false);
            out.put("adbPortOpen", false);
            out.put("adbPaired", false);
            return out;
        }
        out.put("available", true);
        out.put("protocolVersion", reply.getInt("protocol_version", 0));
        out.put("enabled", reply.getBoolean("enabled", false));
        out.put("callerAllowed", reply.getBoolean("caller_allowed", false));
        out.put("allowlistRestricted", reply.getBoolean("allowlist_restricted", false));
        out.put("adbPortOpen", reply.getBoolean("adb_port_open", false));
        out.put("adbPaired", reply.getBoolean("adb_paired", false));
        out.put("callerPackage", reply.getString("caller_package", ""));
        return out;
    }

    private Map<String, Object> performInstall(
            String targetPkg,
            @Nullable List<String> filePaths,
            @Nullable Boolean showNotifications,
            @Nullable Boolean allowSessionFallback
    ) {
        if (filePaths == null || filePaths.isEmpty()) {
            return errorMap(false, STATUS_ERROR, "No APK files provided.");
        }

        // Obtainium's FileProvider authority in AndroidManifest.xml is "${applicationId}".
        final String authority = appContext.getPackageName();
        final ArrayList<Uri> uris = new ArrayList<>(filePaths.size());
        try {
            for (String path : filePaths) {
                if (path == null || path.isEmpty()) continue;
                final File file = new File(path);
                if (!file.isFile()) {
                    revokeAll(targetPkg, uris);
                    return errorMap(false, STATUS_ERROR, "File not found: " + path);
                }
                final Uri uri = FileProvider.getUriForFile(appContext, authority, file);
                appContext.grantUriPermission(
                        targetPkg,
                        uri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION
                );
                uris.add(uri);
            }
        } catch (Exception e) {
            revokeAll(targetPkg, uris);
            return errorMap(
                    false,
                    STATUS_ERROR,
                    "Failed preparing FileProvider URI: " + e.getMessage()
            );
        }

        if (uris.isEmpty()) {
            return errorMap(false, STATUS_ERROR, "No valid APK files provided.");
        }

        try {
            final Bundle payload = new Bundle();
            payload.putParcelableArrayList("uris", uris);
            // Omit when null so Auto TCP/IP 5555 honors its own fallback preference.
            if (allowSessionFallback != null) {
                payload.putBoolean("allow_session_fallback", allowSessionFallback);
            }
            if (showNotifications != null) {
                payload.putBoolean("show_notifications", showNotifications);
            }

            final Bundle reply = sendAndAwait(
                    targetPkg,
                    MSG_INSTALL,
                    MSG_INSTALL_RESULT,
                    payload,
                    300L
            );
            if (reply == null) {
                return errorMap(
                        false,
                        STATUS_ERROR,
                        "Failed to bind or timed out waiting for silent bridge on " + targetPkg
                );
            }

            final Map<String, Object> out = new HashMap<>();
            out.put("bridgeBound", true);
            out.put("success", reply.getBoolean("success", false));
            out.put("statusCode", reply.getInt("status_code", STATUS_ERROR));
            out.put("packageName", reply.getString("package_name"));
            out.put("message", reply.getString("message", ""));
            out.put("usedFallback", reply.getBoolean("used_fallback", false));
            out.put("awaitingUserAction", reply.getBoolean("awaiting_user_action", false));
            out.put("selfUpdateDetached", reply.getBoolean("self_update_detached", false));
            return out;
        } finally {
            revokeAll(targetPkg, uris);
        }
    }

    private void revokeAll(String targetPkg, List<Uri> uris) {
        for (Uri uri : uris) {
            try {
                appContext.revokeUriPermission(
                        targetPkg,
                        uri,
                        Intent.FLAG_GRANT_READ_URI_PERMISSION
                );
            } catch (Exception ignored) {
            }
        }
    }

    private Map<String, Object> errorMap(boolean bound, int code, String message) {
        final Map<String, Object> out = new HashMap<>();
        out.put("bridgeBound", bound);
        out.put("success", false);
        out.put("statusCode", code);
        out.put("packageName", null);
        out.put("message", message);
        out.put("usedFallback", false);
        out.put("awaitingUserAction", false);
        out.put("selfUpdateDetached", false);
        return out;
    }

    @Nullable
    private Bundle sendAndAwait(
            String targetPkg,
            int what,
            int expectedReplyWhat,
            Bundle payload,
            long timeoutSeconds
    ) {
        final String requestId = UUID.randomUUID().toString();
        payload.putString("request_id", requestId);

        final HandlerThread replyThread = new HandlerThread("SilentBridgeReply");
        replyThread.start();
        final CountDownLatch latch = new CountDownLatch(1);
        final AtomicReference<Bundle> replyRef = new AtomicReference<>(null);

        final Messenger replyMessenger = new Messenger(
                new Handler(replyThread.getLooper()) {
                    @Override
                    public void handleMessage(@NonNull Message msg) {
                        final Bundle b = msg.getData();
                        if (b == null) return;
                        if (!requestId.equals(b.getString("request_id"))) return;
                        if (msg.what == expectedReplyWhat) {
                            replyRef.set(new Bundle(b));
                            latch.countDown();
                        }
                    }
                }
        );

        final ServiceConnection conn = new ServiceConnection() {
            @Override
            public void onServiceConnected(ComponentName name, IBinder service) {
                try {
                    final Messenger remote = new Messenger(service);
                    final Message outMsg = Message.obtain(null, what);
                    outMsg.setData(payload);
                    outMsg.replyTo = replyMessenger;
                    remote.send(outMsg);
                } catch (Exception e) {
                    latch.countDown();
                }
            }

            @Override
            public void onServiceDisconnected(ComponentName name) {
                latch.countDown();
            }

            @Override
            public void onBindingDied(ComponentName name) {
                latch.countDown();
            }

            @Override
            public void onNullBinding(ComponentName name) {
                latch.countDown();
            }
        };

        final Intent bindIntent = new Intent(ACTION_BIND_SILENT_INSTALLER)
                .setPackage(targetPkg);
        boolean bound = false;
        try {
            bound = appContext.bindService(bindIntent, conn, Context.BIND_AUTO_CREATE);
            if (!bound) {
                return null;
            }
            latch.await(timeoutSeconds, TimeUnit.SECONDS);
            return replyRef.get();
        } catch (Exception e) {
            return null;
        } finally {
            if (bound) {
                try {
                    appContext.unbindService(conn);
                } catch (Exception ignored) {
                }
            }
            replyThread.quitSafely();
        }
    }
}
