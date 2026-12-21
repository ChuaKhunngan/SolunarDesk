# SolunarVDD

Windows User-Mode Indirect Display Driver (UMDF 2.25 / IddCx 1.10) for **SolunarDesk**, derived from [SudoMaker/SudoVDA](https://github.com/SudoMaker/SudoVDA) (MIT / CC0) and the Microsoft Indirect Display Driver Sample.

## Features
- Native **IddCx 1.10** HDR10 / FP16 support on Windows 11 24H2+ (automatically falls back to SDR callbacks on older Windows builds).
- Per-client virtual displays identified by `MonitorGuid`, returning `AdapterLuid + TargetId` directly from `IOCTL_ADD_VIRTUAL_DISPLAY`.
- Arbitrary custom resolutions & refresh rates (up to 8K / 240Hz+), plus automatic 50/75/100/125/150% scale modes.
- Built-in watchdog (default 3s) that cleanly unplugs virtual monitors if the host process exits unexpectedly.
- Distinct Hardware ID (`Root\SolunarDesk\SolunarVDD`), Interface GUID (`{7c9b3a41-6e2d-4f88-9b5a-2c4e8d1a90f3}`), DeviceGroupId (`SolunarVDDGroup`), and Registry path (`HKLM\SOFTWARE\SolunarDesk\SolunarVDD`) so it never conflicts with Apollo / SudoVDA.

## Build (Windows x64 / ARM64)
Requires Visual Studio 2022 Build Tools and Windows Driver Kit (WDK) 10.0.26100+:

```powershell
msbuild SolunarVDD.sln /p:Configuration=Release /p:Platform=x64
```

## Signing & UAC Installation
Because SolunarVDD is a **user-mode (UMDF)** driver (`SolunarVDD.dll` hosted by `WUDFHost.exe`) rather than a kernel-mode `.sys` driver, it is **not** blocked by Secure Boot KMCI. Importing the signing `.cer` into `LocalMachine\Root` and `LocalMachine\TrustedPublisher` under UAC elevation allows clean, silent installation via `pnputil` / SetupAPI on stock Windows 10/11 with Secure Boot enabled.
