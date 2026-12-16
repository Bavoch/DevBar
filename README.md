# DevBar：macOS 菜单栏项目启动器

DevBar 把用 AI 做的网站、应用和本地服务集中在 macOS 菜单栏，随时运行、打开或停止。

[下载 DevBar](https://github.com/Bavoch/DevBar/releases) · [产品官网](https://bavoch.github.io/DevBar/) · [报告问题](https://github.com/Bavoch/DevBar/issues)

## 功能

- 在菜单栏添加、搜索和管理本地项目；运行中的在上、已停止的在下，各自按最近操作排序。
- 一键运行或停止项目，网页或应用入口就绪后自动打开一次。
- 优先使用项目已有的开发命令，保留原有的源码监听与热更新。
- 识别常见 Web、API、Node、Python、Swift、Rust、Go、Electron、Tauri 项目及工作区中的子项目。
- 使用工程声明的完整开发入口，或组合启动可识别的独立前后端。
- 直接预览静态 HTML；用独立的 Chromium 或 Chrome for Testing 加载完整的 Manifest V3 插件源码。
- 显示启动状态与失败原因，保存运行日志；无法识别入口时可设置开发命令。
- 退出 DevBar 后保留正在运行的项目，再次打开可继续管理。
- 无需账户，项目列表和日志保存在本机，使用 MIT 许可证开源。

手机应用、浏览器插件、小程序、容器和宿主插件需要对应的设备、工具或配置，详见[平台说明](docs/platform-matrix.md)。识别结果取决于项目声明与本机环境。

## 截图

![DevBar 菜单栏面板中的示例项目列表](website/assets/devbar-panel.png)

## 安装与使用

需要 macOS 13 或更新版本。日常使用 DevBar 无需 Node 或终端，具体项目所需的运行环境与依赖仍需安装。

[下载 v0.16.1（Apple Silicon ZIP）](https://github.com/Bavoch/DevBar/releases/download/v0.16.1/DevBar-0.16.1-arm64-adhoc.zip) · [SHA-256 校验文件](https://github.com/Bavoch/DevBar/releases/download/v0.16.1/DevBar-0.16.1-arm64-adhoc.zip.sha256)

解压后将 DevBar 拖入「应用程序」，打开后从菜单栏进入。升级时先退出 DevBar，再替换应用，项目列表和日志会保留。

安装包使用 ad-hoc 签名，未经 Apple 公证。首次打开可能被 Gatekeeper 拦截。确认下载来源和校验和后，可在「系统设置 → 隐私与安全性」中为 DevBar 选择「仍要打开」。

1. 点击菜单栏中的 DevBar，再点 **＋**，选择项目文件夹。
2. 点 **运行**，等待网页或应用自动打开；之后可点击项目名称再次打开。后台服务与脚本保持后台运行。
3. 点 **停止** 结束该项目的受管进程；在 **更多** 中重启运行中的项目、打开目录或调整设置。

列表自动排序：运行中的项目在上，已停止的项目在下；各自按最近操作从新到旧排列，刷新和重启后保留操作顺序。

添加和发现项目不会执行工程代码、安装依赖或部署。运行时使用项目原有的开发工具；遇到安装版冲突会提示处理，不会自行关闭或替换安装版。“运行中”表示本地命令或应用正在运行，不代表业务功能已通过验收。

项目列表和日志保存在 `~/Library/Application Support/DevBar`。移除记录不会删除项目文件。分享日志前，请检查其中是否包含敏感内容。

## 开发配置

需要 macOS 13 或更新版本、支持 Swift 5.9 或更新版本的 Xcode Command Line Tools，以及用于开发脚本的 Node/npm。

```sh
git clone https://github.com/Bavoch/DevBar.git
cd DevBar
npm run dev
```

开发命令编译并启动原生应用，监听源码变更后自动重新编译和重启。使用 `npm run dev:status` 查看状态，使用 `npm run dev:stop` 停止开发会话。

如需构建应用包，运行：

```sh
zsh scripts/build.sh
```

产物位于 `dist/DevBar.app`，默认使用 ad-hoc 签名。构建无需 Node；分发与验收步骤见[发布文档](docs/release.md)。

CLI 与 `.devbar.json` 的显式配置见[集成说明](docs/sync-contract.md)。配置可执行命令，运行前应先审阅。

[贡献指南](CONTRIBUTING.md) · [安全报告](SECURITY.md) · [变更记录](CHANGELOG.md) · [产品原则](docs/product-principles.md)

## 许可证

Copyright © 2026 Bavoch。使用 [MIT 许可证](LICENSE)。
