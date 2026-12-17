# SolunarDesk Privacy Policy

**Effective Date:** December 16, 2026

This Privacy Policy describes how **SolunarDesk** (including the Windows Portable, Windows MSIX / Microsoft Store, and macOS desktop applications) handles information when you install and use the software.

---

## 1. Overview

SolunarDesk is an open-source remote desktop application designed with a local-first, privacy-respecting architecture.

- **No tracking or advertising:** SolunarDesk does **not** include third-party analytics, advertising SDKs, behavioral tracking, or telemetry services.
- **No developer access to session content:** Your screen video, audio, clipboard, files, keystrokes, mouse/gamepad input, and remote terminal sessions are **never** collected, inspected, logged, or stored by the developer.
- **End-to-end encrypted sessions:** All remote desktop sessions are protected with end-to-end authenticated encryption between your devices.

---

## 2. Information Processed by the Application

### 2.1 Local Configuration & Device Identity
When you run SolunarDesk, the application generates a random Device ID and cryptographic keypair (`Ed25519`) stored locally on your device, alongside your application settings, saved peer list, and optional local diagnostic log files. This data stays on your device and is not uploaded to any analytics server.

### 2.2 Network Signaling & Relay (`internetClient`)
To establish peer-to-peer (P2P) remote connections across networks, SolunarDesk communicates with a signaling server (`solunar-signal`) — either the default public signaling server or a self-hosted server you configure:

- **Signaling metadata:** Your Device ID, public key, and network endpoint information (IP address and port) are transiently processed in memory by the signaling server solely to discover peers and coordinate NAT traversal.
- **Encrypted relay fallback:** When a direct P2P connection cannot be established, encrypted session packets are forwarded through a relay server (`solunar-relay`). The relay server only sees encrypted packets and cannot decrypt your session content.
- **Self-hosting option:** If you prefer complete control over all signaling and relay infrastructure, you can host your own `solunar-signal` and `solunar-relay` servers using the guide in [`deploy/README.md`](deploy/README.md).

### 2.3 Remote Session Data & System Capabilities (`runFullTrust`)
SolunarDesk requests desktop and full-trust capabilities solely to deliver core remote desktop functionality when initiated or enabled by you:

- **Display & Audio Capture:** Capturing your screen and system audio to stream to an authorized remote viewer.
- **Input & Peripherals:** Receiving and injecting keyboard, mouse, and optional gamepad input, as well as optional microphone or camera streams when explicitly enabled by the user.
- **File Transfer & Remote Terminal:** Reading/writing files you explicitly transfer and running terminal shells you explicitly open.
- **Clipboard Sync:** Synchronizing clipboard contents between connected devices when enabled in session settings.
- **Background Service & Unattended Access:** Running an optional local background service (if enabled by you) to support unattended access and UAC prompt interaction.

None of this data is shared with third parties or retained by the developer.

### 2.4 Software Updates
- **Microsoft Store / MSIX builds:** Application updates are managed directly by the Microsoft Store and Windows.
- **Standalone Portable / macOS builds:** When checking for updates, the application queries GitHub Releases directly to retrieve the latest release metadata and binary archive.

---

## 3. Data Sharing & Third Parties

SolunarDesk does not sell, rent, or share personal information with third parties. Network traffic is exchanged only with:
1. The remote devices you explicitly connect to.
2. The signaling/relay server you use (default or self-hosted).
3. GitHub Releases (only on standalone builds when checking for or downloading updates).

---

## 4. Data Retention & Your Controls

- **Local data:** All settings, saved connections, and local logs remain under your control on your device. You can delete them at any time by uninstalling the application and removing its local configuration directory.
- **Permissions:** You can disable unattended access, clipboard sync, audio/microphone redirection, or revoke OS-level permissions (Screen Recording, Accessibility, Firewall rules) at any time.

---

## 5. Children's Privacy

SolunarDesk is a general-purpose remote desktop utility and does not knowingly collect personal information from children.

---

## 6. Changes to This Policy

We may update this Privacy Policy from time to time to reflect changes in the application or legal requirements. Updates will be published in this document with an updated effective date.

---

## 7. Contact

If you have questions or privacy inquiries regarding SolunarDesk, please open an issue on the SolunarDesk GitHub repository (`ChuaKhunngan/SolunarDesk`).
