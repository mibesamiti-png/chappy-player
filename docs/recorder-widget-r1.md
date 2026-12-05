# Recorder widget R1 — visible launcher preview (2026-12-06)

Scope: Android home screen, nominal 2×1, two actions: 設定 / 録画画面. The widget identifies the camera recorder explicitly and does not start camera capture. The user opens the visible Recorder and uses its existing recording controls. No music-player disguise, hidden recording, background launch of capture, permission changes, or notification changes.

- Fixed installed mini-app ID local.chappy.recorder; missing app is reported without auto-install.
- Immutable activity PendingIntents; receiver has no camera or recording service call.
- Settings action opens the existing smart recording settings on compatible Recorder versions. Older versions retain normal visible settings.
- Existing active routes are not closed or replaced; if another mini-app or dialog is open, navigation may require returning to the Player home first. No interference with active recording.
- Existing camera/quality/motion/privacy/storage/notification behavior is unchanged. No extra Android permission.
- Generated Android resources and manifest registration go through tools/patch_android.py, consistent with the project build pipeline.
- APK host update required; mini-app-only update is insufficient. No signed release or catalog promotion in R1.

Acceptance: manifest idempotence / resources copied / non-exported receiver, Flutter analyze and test, Android compatibility build; on physical device test add/remove widget, both actions from cold and warm start, missing recorder, other active app, no capture before explicit in-app action, existing recording controls and notification unchanged. R1 does not claim physical QA or signed release.
