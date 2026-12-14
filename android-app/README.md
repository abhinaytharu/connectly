# Connectly for Android

The Flutter Android companion hosts a temporary file-transfer session on the
local Wi-Fi network. It can receive files from a browser or share files for
browser downloads. Received files are saved in the public `Download/Connectly`
folder.

## Requirements

- Flutter SDK and Dart
- Android SDK and a connected Android device or emulator

## Run and test

From this directory:

```powershell
flutter pub get
flutter analyze
flutter test
flutter run
```

To build a debug APK:

```powershell
flutter build apk --debug
```

The APK is written to
`build/app/outputs/flutter-apk/app-debug.apk`. Both devices must be on the
same Wi-Fi network or hotspot. Android may ask for network or notification
permissions while Connectly is running a transfer session.
