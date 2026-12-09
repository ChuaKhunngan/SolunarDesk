# SolunarDesk

> 🚧 **当前建设中（Work in Progress）**

**SolunarDesk**（Sun + Lunar）是一款面向激进 P2P 打洞与超低延迟串流的开源远程桌面客户端，聚焦直连穿透能力、低延迟传输体验与可热替换的网络传输内核。

本项目基于开源项目 [RustDesk](https://github.com/rustdesk/rustdesk)（`1.5.4`，commit `3996bcf`）与 [rustdesk-server](https://github.com/rustdesk/rustdesk-server)（commit `691a45e8`）fork 而来并进行二次开发。

## 核心特性 / Highlights

- **激进 P2P 打洞与低延迟串流（Sun + Lunar）**：围绕直连传输、专用输入通道与自适应画质优化远程控制延迟与穿透成功率。
- **一键自动模式（Auto Mode）**：开箱即用的推荐传输与编码预设，简化桌面端日常配置。
- **可热替换网络内核（`soluna-net-plugin`）**：支持在运行时通过 `libsoluna_net.{dylib,so}` / `soluna_net.dll` 动态加载并切换独立编译的传输内核，异常时自动回退至内置 `soluna-transport`。

## 开源协议 / License

本项目沿用原项目的 **GNU Affero General Public License v3.0 (AGPL-3.0)** 协议开源，详见 [LICENCE](LICENCE)。
