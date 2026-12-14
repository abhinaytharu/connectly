# Connectly

Connectly provides Windows desktop and Android apps for sending files directly between nearby devices on the same Wi-Fi network. The desktop app displays a QR code that opens a temporary transfer page in a phone's browser. The Android companion can also host a transfer session and show its own QR code. Files are transferred over the local network without a cloud account.

## Development

Install the prerequisites for [Tauri 2 on Windows](https://tauri.app/start/prerequisites/), then run:

```powershell
npm install
npm run tauri dev
```

The desktop application is built with Tauri, Svelte, and TypeScript. Its Rust backend runs the temporary Axum transfer server. Received files are saved in a session-specific folder under `Downloads\Connectly`.

The Flutter Android companion is in [`android-app/`](./android-app/README.md).

Both devices must be connected to the same Wi-Fi network or hotspot. Windows Firewall may ask to allow Connectly to communicate on private networks.

## License

Connectly is licensed under the [MIT License](./LICENSE).
