# 文件空间 · 鸿蒙手机版

面向 FileBrowser Quantum 的 HarmonyOS 手机客户端。应用支持目录浏览、搜索和排序、批量上传下载、ZIP 下载、预览，以及新建、重命名、复制、移动和删除文件。

文件页可切换列表或网格，按类型筛选，也可以提交跨目录搜索。底栏的「收藏」和「最近」可快速返回常用文件。传输记录保存在本机，失败的下载可从记录中重试。支持编辑小型文本文件，以及在服务器上压缩和解压文件。跨目录搜索依赖服务器的搜索索引。

## 连接服务器

从 [GitHub Releases](https://github.com/yhxi/FileBrowser-HarmonyOS/releases/latest) 下载未签名 HAP。使用自己的 HarmonyOS 签名工具签名并安装。首次启动填写服务器根地址、账号和密码，可先点「测试连接」确认能登录并读取文件目录。服务器设在私有网络时，手机需要能访问该网络。

登录后，凭据保存在鸿蒙安全存储。应用会尝试恢复会话或自动登录。服务器要求双重验证时，需要输入最新的验证码。主动退出登录会清除保存的凭据。右上角的设置提供服务器设置、账号管理、显示与排序、传输记录和版本更新。

## 版本更新

在应用中打开「版本更新」。可用更新从 GitHub Releases 下载，应用会对照发布页的 SHA-256 校验安装包。下载完成后点「打开」，在系统文件打开菜单中选择可处理 HAP 的签名工具。签名工具没有出现在菜单中时，可用「保存到文件」后从签名工具导入。应用重启会恢复待处理的更新包。安装新版本后，已完成的待更新状态会清除。覆盖安装时，请沿用原版本的应用签名身份。

## 构建和发布

使用华为 Command Line Tools，设置 `DEVECO_SDK_HOME`，或使用工具包的 `bin/hvigorw` 以自动发现内置 SDK。

```powershell
hvigorw --mode module -p product=default -p module=entry@default -p buildMode=release assembleHap --no-daemon
```

构建输出位于 `entry/build/default/outputs/default/entry-default-unsigned.hap`。发布时递增 `AppScope/app.json5` 中的 `versionCode` 和 `versionName`，发布标签使用 `v<versionName>`，将未签名 HAP 命名为 `FileBrowser-HarmonyOS-<versionName>-unsigned.hap` 后作为正式 Release 附件上传。
