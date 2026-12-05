"""Smoke-test Android media permission patch without Flutter/Android SDK.

The patch must keep runtime camera/microphone consent AND add the normal
MODIFY_AUDIO_SETTINGS permission to unblock some Android WebRTC audio inputs.
No native recording API or background capture permission is exposed.
"""
from pathlib import Path
import subprocess
import sys
import tempfile
from xml.etree import ElementTree as ET

PROJECT = Path(__file__).resolve().parent.parent
ANDROID = "{http://schemas.android.com/apk/res/android}"

with tempfile.TemporaryDirectory(prefix="chappy_media_manifest_") as root_name:
    root = Path(root_name)
    manifest = root / "android/app/src/main/AndroidManifest.xml"
    manifest.parent.mkdir(parents=True)
    manifest.write_text(
        '<?xml version="1.0" encoding="utf-8"?>'
        '<manifest xmlns:android="http://schemas.android.com/apk/res/android">'
        '<application><activity android:name=".MainActivity" /></application>'
        '</manifest>',
        encoding="utf-8",
    )
    kotlin = root / "android/app/src/main/kotlin/dev/chappy/chappy_player/MainActivity.kt"
    kotlin.parent.mkdir(parents=True)
    kotlin.write_text("package dev.chappy.chappy_player\n", encoding="utf-8")
    gradle = root / "android/app/build.gradle.kts"
    gradle.write_text(
        "android { defaultConfig { minSdk = flutter.minSdkVersion } }\n",
        encoding="utf-8",
    )
    templates = root / "tools/android"
    templates.mkdir(parents=True)
    for name in ["MainActivity.kt", "chappy_update_paths.xml",
                 "NativeMicCapture.kt", "NativeVideoRecorder.kt",
                 "RecorderConfirmationPreferences.kt",
                 "NativeMotionAnalyzer.kt", "ChappyCameraService.kt",
                 "NativeMiniAppDevices.kt", "NativeVideoExport.kt",
                 "NativeMiniAppDocuments.kt", "NativeVideoZipBackup.kt",
                 "NativeVideoZipRestore.kt", "NativeMiniAppAssets.kt",
                 "NativeNetworkDiscovery.kt", "NativeRouterIdentity.kt",
                 "NativeTrafficCounters.kt",
                 "NativePcIdentity.kt", "NativePcProof.kt",
                 "NativeVerifiedPcHistory.kt",
                 "ChappyMacroAccessibilityService.kt",
                 "ChappyMacroLabActivity.kt",
                 "chappy_macro_accessibility_config.xml",
                 "chappy_macro_strings.xml",
                 "RecorderWidgetProvider.kt", "chappy_recorder_widget.xml",
                 "chappy_recorder_widget_info.xml"]:
        (templates / name).write_bytes(
            (PROJECT / "tools/android" / name).read_bytes()
        )
    for _ in range(2):
        subprocess.run(
            [sys.executable, str(PROJECT / "tools/patch_android.py")],
            cwd=root, capture_output=True, text=True, check=True,
        )
    native_class = root / "android/app/src/main/kotlin/dev/chappy/chappy_player/NativeMicCapture.kt"
    assert native_class.read_bytes() == (
        PROJECT / "tools/android/NativeMicCapture.kt"
    ).read_bytes()
    video_class = native_class.with_name("NativeVideoRecorder.kt")
    assert video_class.read_bytes() == (
        PROJECT / "tools/android/NativeVideoRecorder.kt"
    ).read_bytes()
    service_class = native_class.with_name("ChappyCameraService.kt")
    assert service_class.read_bytes() == (
        PROJECT / "tools/android/ChappyCameraService.kt"
    ).read_bytes()
    motion_class = native_class.with_name("NativeMotionAnalyzer.kt")
    assert motion_class.read_bytes() == (
        PROJECT / "tools/android/NativeMotionAnalyzer.kt"
    ).read_bytes()
    for name in ("NativeMiniAppDevices.kt", "NativeVideoExport.kt",
                 "NativeMiniAppDocuments.kt", "NativeVideoZipBackup.kt",
                 "NativeVideoZipRestore.kt", "NativeMiniAppAssets.kt",
                 "NativeNetworkDiscovery.kt", "NativeRouterIdentity.kt",
                 "NativeTrafficCounters.kt",
                 "NativePcIdentity.kt", "NativePcProof.kt",
                 "NativeVerifiedPcHistory.kt",
                 "ChappyMacroAccessibilityService.kt",
                 "ChappyMacroLabActivity.kt"):
        copied = native_class.with_name(name)
        assert copied.read_bytes() == (PROJECT / "tools/android" / name).read_bytes()
    macro_config = root / "android/app/src/main/res/xml/chappy_macro_accessibility_config.xml"
    macro_strings = root / "android/app/src/main/res/values/chappy_macro_strings.xml"
    assert macro_config.read_bytes() == (
        PROJECT / "tools/android/chappy_macro_accessibility_config.xml"
    ).read_bytes()
    assert macro_strings.read_bytes() == (
        PROJECT / "tools/android/chappy_macro_strings.xml"
    ).read_bytes()
    macro_root = ET.parse(macro_config).getroot()
    assert macro_root.get(ANDROID + "canRetrieveWindowContent") == "true"
    assert macro_root.get(ANDROID + "canPerformGestures") == "false"
    assert macro_root.get(ANDROID + "isAccessibilityTool") == "false"
    gradle_text = gradle.read_text(encoding="utf-8")
    assert gradle_text.count('androidx.camera:camera-video:1.5.3') == 1
    assert gradle_text.count('androidx.camera:camera-lifecycle:1.5.3') == 1
    assert gradle_text.count('androidx.camera:camera-camera2:1.5.3') == 1
    assert "minSdk = 24" in gradle_text
    parsed = ET.parse(manifest).getroot()
    actual = [
        node.get(ANDROID + "name")
        for node in parsed.findall("uses-permission")
    ]
    for permission in [
        "android.permission.INTERNET",
        "android.permission.CAMERA",
        "android.permission.RECORD_AUDIO",
        "android.permission.MODIFY_AUDIO_SETTINGS",
        "android.permission.VIBRATE",
        "android.permission.ACCESS_NETWORK_STATE",
        "android.permission.CHANGE_WIFI_MULTICAST_STATE",
        "android.permission.FOREGROUND_SERVICE",
        "android.permission.FOREGROUND_SERVICE_CAMERA",
        "android.permission.FOREGROUND_SERVICE_MICROPHONE",
        "android.permission.POST_NOTIFICATIONS",
    ]:
        assert actual.count(permission) == 1, (permission, actual)
    application = parsed.find("application")
    assert application is not None
    services = application.findall("service")
    assert len([node for node in services
                if node.get(ANDROID + "name") ==
                "dev.chappy.chappy_player.ChappyCameraService" and
                node.get(ANDROID + "exported") == "false" and
                node.get(ANDROID + "foregroundServiceType") ==
                "camera|microphone"]) == 1
    macro = [node for node in services
             if node.get(ANDROID + "name") ==
             "dev.chappy.chappy_player.ChappyMacroAccessibilityService"]
    assert len(macro) == 1
    assert macro[0].get(ANDROID + "permission") == (
        "android.permission.BIND_ACCESSIBILITY_SERVICE"
    )
    assert macro[0].get(ANDROID + "exported") == "true"
    assert [node.get(ANDROID + "name")
            for node in macro[0].findall("intent-filter/action")] == [
        "android.accessibilityservice.AccessibilityService"
    ]
    macro_meta = macro[0].find("meta-data")
    assert macro_meta is not None
    assert macro_meta.get(ANDROID + "resource") == (
        "@xml/chappy_macro_accessibility_config"
    )
    macro_activities = [node for node in application.findall("activity")
                        if node.get(ANDROID + "name") ==
                        "dev.chappy.chappy_player.ChappyMacroLabActivity"]
    assert len(macro_activities) == 1
    assert macro_activities[0].get(ANDROID + "exported") == "false"
    receivers = application.findall("receiver")
    assert len([node for node in receivers
                if node.get(ANDROID + "name") ==
                "dev.chappy.chappy_player.ChappyRecordingStopReceiver" and
                node.get(ANDROID + "exported") == "false"]) == 1
    widgets = [node for node in receivers
               if node.get(ANDROID + "name") ==
               "dev.chappy.chappy_player.RecorderWidgetProvider"]
    assert len(widgets) == 1
    assert widgets[0].get(ANDROID + "exported") == "false"
    assert widgets[0].find("meta-data").get(ANDROID + "resource") == (
        "@xml/chappy_recorder_widget_info"
    )
    assert [node.get(ANDROID + "name")
            for node in widgets[0].findall("intent-filter/action")] == [
        "android.appwidget.action.APPWIDGET_UPDATE"
    ]
    assert native_class.with_name("RecorderWidgetProvider.kt").read_bytes() == (
        PROJECT / "tools/android/RecorderWidgetProvider.kt"
    ).read_bytes()
    provider = (PROJECT / "tools/android/RecorderWidgetProvider.kt").read_text()
    assert "PendingIntent.getActivity(" in provider
    assert "PendingIntent.FLAG_IMMUTABLE" in provider
    assert "startService(" not in provider and "startForegroundService(" not in provider
    for resource, kind in (("chappy_recorder_widget.xml", "layout"),
                           ("chappy_recorder_widget_info.xml", "xml")):
        copied = root / "android/app/src/main/res" / kind / resource
        assert copied.read_bytes() == (PROJECT / "tools/android" / resource).read_bytes()
        ET.parse(copied)
    config_activities = [node for node in application.findall("activity")
                         if node.get(ANDROID + "name") ==
                         "dev.chappy.chappy_player.RecorderWidgetAppearanceActivity"]
    assert len(config_activities) == 1
    assert config_activities[0].get(ANDROID + "exported") == "true"
    assert [node.get(ANDROID + "name")
            for node in config_activities[0].findall("intent-filter/action")] == [
        "android.appwidget.action.APPWIDGET_CONFIGURE"
    ]
    widget_info = ET.parse(root / "android/app/src/main/res/xml/chappy_recorder_widget_info.xml").getroot()
    assert widget_info.get(ANDROID + "configure") == (
        "dev.chappy.chappy_player.RecorderWidgetAppearanceActivity"
    )
    assert widget_info.get(ANDROID + "widgetFeatures") == "reconfigurable|configuration_optional"
    widget_layout = ET.parse(root / "android/app/src/main/res/layout/chappy_recorder_widget.xml").getroot()
    assert widget_layout.get(ANDROID + "id") == "@+id/recorder_widget_root"
    assert [node.get(ANDROID + "text") for node in widget_layout.findall(".//TextView")] == ["設定", "録画画面"]
    assert "manager.getAppWidgetInfo(id)?.provider != ownProvider" in provider
    assert "RecorderWidgetAppearance.remove(context, ids)" in provider
    assert "setImageViewBitmap" in provider
    assert "Intent.ACTION_OPEN_DOCUMENT" in provider
    assert "2 * 1024 * 1024" in provider
    assert "ACTION_SCREEN_OFF" in provider
    assert any(node.get(ANDROID + "id") == "@+id/recorder_widget_fixed_camera"
               for node in widget_layout.findall(".//ImageView"))
    assert "setTextViewText(" not in provider
    for name in ["android.hardware.camera.any", "android.hardware.microphone"]:
        features = [
            feature for feature in parsed.findall("uses-feature")
            if feature.get(ANDROID + "name") == name
        ]
        assert len(features) == 1
        assert features[0].get(ANDROID + "required") == "false"

# Gear opens the existing basic camera settings, without initiating capture.
runner = (PROJECT / "lib/screens/app_runner_page.dart").read_text(encoding="utf-8")
gear_navigation = runner.split("Future<void> _showRecorderSettings(", 1)[1].split("@override", 1)[0]
assert 'getElementById("lensBack")' in gear_navigation
assert 'closest("section")' in gear_navigation
assert "scrollIntoView" in gear_navigation
assert ".click()" not in gear_navigation
recorder_html = (PROJECT / "sample_apps/video_recorder/index.html").read_text(encoding="utf-8")
for control in ("lensBack", "lensFront", "videoQuality", "videoStorage", "videoAudio"):
    assert f'id="{control}"' in recorder_html

# Pin flow is a first-party foreground action, not a mini-app bridge.
host = (PROJECT / "tools/android/MainActivity.kt").read_text(encoding="utf-8")
pin = host.split("private fun recorderWidgetPinStatus(", 1)[1].split(
    "private fun captureRecorderWidgetIntent(", 1)[0]
assert "manager.installedProviders.any" in pin
assert "manager.getAppWidgetIds(provider).size" in pin
assert "Build.VERSION_CODES.O" in pin
assert "manager.isRequestPinAppWidgetSupported" in pin
assert "!micActivityVisible" in pin
assert "manager.requestPinAppWidget(provider, null, null)" in pin
assert pin.index("!micActivityVisible") < pin.index("manager.requestPinAppWidget(")
assert "startService(" not in pin and "startForegroundService(" not in pin
assert "nativeVideo" not in pin
home = (PROJECT / "lib/main.dart").read_text(encoding="utf-8")
assert "home_recorder_widget_pin" in home
assert "_recorderWidgetPin(request: true)" in home
assert "_recorderWidgetPin(request: false)" in home
assert "'requested' => 'ホームアプリに追加を要求しました。" in home

print("Android media manifest permission patch smoke test passed")
