# Recorder widget R1 — visible launcher preview (2026-12-06)

Scope: Android home screen, nominal 2×1, two actions: 設定 / 録画画面. The widget identifies the camera recorder explicitly and does not start camera capture. The user opens the visible Recorder and uses its existing recording controls. No music-player disguise, hidden recording, background launch of capture, permission changes, or notification changes.

- Fixed installed mini-app ID local.chappy.recorder; missing app is reported without auto-install.
- Immutable activity PendingIntents; receiver has no camera or recording service call.
- Settings action opens the existing basic camera settings card (camera direction, quality, save destination, microphone audio). The smart recording settings remain available below.
- Existing active routes are not closed or replaced; if another mini-app or dialog is open, navigation may require returning to the Player home first. No interference with active recording.
- Existing camera/quality/motion/privacy/storage/notification behavior is unchanged. No extra Android permission.
- Generated Android resources and manifest registration go through tools/patch_android.py, consistent with the project build pipeline.
- APK host update required; mini-app-only update is insufficient. No signed release or catalog promotion in R1.

Acceptance: manifest idempotence / resources copied / non-exported receiver, Flutter analyze and test, Android compatibility build; on physical device test add/remove widget, both actions from cold and warm start, missing recorder, other active app, no capture before explicit in-app action, existing recording controls and notification unchanged. R1 does not claim physical QA or signed release.

## R1 appearance customization (2026-12-06)

Each widget instance stores its own appearance in private preferences, separate from recording settings. Two settings-icon choices (settings/tools), two capture-icon choices (camera/video camera), four dark backgrounds, live preview, save/cancel. Labels, accessibility descriptions and navigation actions remain fixed. Music-player disguise is outside scope; custom artwork is added below. Android 12+ compatible launchers can reconfigure via long-press; older launchers generally show configuration on addition. Default appearance remains available. Deleting a widget clears that instance's preferences. No changes to camera, permissions, or recording flow.

R1 original Quick CI passed (47552860953); compatibility build 47552860764 failed resolving Gradle dependencies from the network before compilation, not proof of a source failure or success. Recheck latest head. QA: add two widgets, choose different appearances, cancel edits, save/reconfigure, reboot, remove one without changing the other, verify fixed labels/accessibility/navigation, and confirm existing capture behavior. Device checks pending.

## R1 artwork and visible recording option
User-selected image artwork for either button via Android's document picker, no storage permission. Up to 2 MiB encoded input, max 8192px each dimension, decode sampled and resize to 64px longest side, store a small PNG in per-widget private preferences. Fixed text and separate camera mark remain visible; artwork cannot alter action or labels. Cancel and per-instance deletion retain the previous semantics.
A per-widget selector chooses whether opening Recorder displays its regular screen or scrolls to its existing screen-off option. It does not start recording, change recording permissions, or click the button; the user chooses the existing visible control. Existing notification and stop behavior unchanged. Image picker lifecycle, launcher sizing, and physical camera behavior require device validation.

## Basic settings navigation (2026-12-06)
The gear action now scrolls to the existing card containing front/back camera, 720p/1080p, private/gallery destination and microphone audio. All controls remain the mini-app's existing controls; no duplicate settings or capture entry point was added. These four fields are page-local in the existing mini-app, so reopening a new runner still resets them to the mini-app defaults; this change does not claim durable camera preferences. Previous head 2e202be passed Quick CI 47554301851 and Android compatibility build 47554301880. New head requires CI and physical-device navigation checks.

## Direct pin and launcher diagnostics (2026-12-06)
The user reported that the widget did not appear in the Xiaomi launcher list after installing the previous Debug APK. The exact cause is not established. The Player home now has a Chappy Recorder ウィジェット card, with a tap to request pinning and an info icon to query Android registration, launcher pin support and the count of currently bound widgets. Pinning checks the installed Recorder, Android API 26+, the actual provider registry, the launcher capability and foreground Activity. The returned boolean is treated as a request only, never proof that a widget was placed. A fresh status check reports placement count. Unsupported or rejected requests are explained without silent retries. No camera start, permission changes, widget identity changes or mini-app source changes. Previous head 9c6850e passed Quick CI 47555044347 and compatibility APK build 47555044327. This new head needs CI and actual Xiaomi launcher testing. Official API: https://developer.android.com/develop/ui/views/appwidgets/discoverability
