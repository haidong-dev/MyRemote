# Security Policy

## Architecture Security Guarantees

- **End-to-End Encrypted Media & Input**: Video, audio, keyboard, mouse, clipboard, and file transfers flow over WebRTC **DTLS/SRTP/SCTP** encrypted channels, preferring direct P2P whenever network topology permits.
- **Self-Hosted Control**: You run your own `server/` signaling binary and `coturn` relay. No third-party cloud service sees your screen, password, or input events.
- **Keychain Credential Storage**: Access passwords on iOS are stored in the iOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
- **Emergency Local Disconnect**: Pressing `ESC` 3 times within 1.2 seconds on the host Mac immediately terminates the active remote session and restores display geometry.

## Reporting a Vulnerability

If you discover a security vulnerability, please open a private GitHub Security Advisory on this repository or contact the maintainer before disclosing publicly.
