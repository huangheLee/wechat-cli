# WeChat CLI

**用终端控制微信的命令行工具**

> 基于 macOS Accessibility API（无障碍接口），零注入、零逆向、零破解。
> 纯粹通过读取和操作 UI 元素来实现所有功能。

## 为什么做这个？

微信没有开放 API，但 macOS 的 Accessibility API 可以读取任何应用的 UI 树。
这意味着：不需要抓包、不需要逆向、不需要注入 dylib——只要微信窗口在运行，你就能用命令行完全控制它。

使用 Swift 和 macOS 系统框架。微信 4.2 的列表和消息读取范围取决于当前界面已加载的内容。

## 功能一览

### 会话管理

| 命令 | 说明 |
|------|------|
| `wechat list` | 列出已加载的会话 |
| `wechat unread` | 只看未读消息 |
| `wechat search <关键词>` | 搜索会话 |
| `wechat open <联系人>` | 打开某个会话 |
| `wechat recent [N]` | 最近 N 个活跃会话（默认 10）|
| `wechat count` | 会话统计 |
| `wechat muted` | 列出已免打扰的会话 |
| `wechat pin/unpin <联系人>` | 置顶/取消置顶 |
| `wechat mute/unmute <联系人>` | 免打扰/取消免打扰 |
| `wechat refresh` | 强制刷新缓存 |

### 消息读写

| 命令 | 说明 |
|------|------|
| `wechat read <联系人>` | 读取聊天记录 |
| `wechat send <联系人> <消息>` | 发送文本消息 |
| `wechat reply <联系人> <消息>` | 快速回复 |
| `wechat history <联系人>` | 导出聊天历史 |
| `wechat export <联系人> [文件路径] [--json]` | 默认导出文本。加 `--json` 时导出 JSON，与文件扩展名无关。省略路径时直接输出内容，指定路径时终端只显示导出状态 |
| `wechat quote <联系人> <消息>` | 引用回复 |
| `wechat at <联系人> <@某人> <消息>` | 群聊 @ 某人 |
| `wechat forward <来源会话>` | 打开最后一条可见消息的转发窗口，手动选择接收人 |
| `wechat forward <来源会话> -- <目标会话>` | 精确匹配并核对唯一收件人后提交转发 |
| `wechat forward --dry-run <来源会话> -- <目标会话>` | 预检收件人后取消，不发送 |

打开会话可能会标记已读。转发依赖消息气泡可见和右键菜单提供「转发」选项。预检会短暂打开微信转发框。

### 多媒体

| 命令 | 说明 |
|------|------|
| `wechat sendimg [--dry-run] <联系人> [--] <图片路径>` | 发送图片 |
| `wechat sendfile [--dry-run] <联系人> [--] <文件路径>` | 发送文件 |
| `wechat sticker <联系人>` | 发送表情 |
| `wechat screenshot <联系人>` | 截图发送 |
| `wechat call <联系人>` | 发起通话 |

路径含空格时请加引号。附件命令使用系统剪贴板。微信 4.2 可用 `--dry-run` 预检文件和会话，不发送。若输入框已有一张图片，`sendimg` 会复制草稿进行像素比对，完全一致时复用草稿。发送状态不明时请先检查聊天记录，避免重复发送。

### 监控与自动化

| 命令 | 说明 |
|------|------|
| `wechat monitor <联系人>` | 实时监控某人消息 |
| `wechat watch [秒]` | 监控所有会话变化（默认 5 秒）|
| `wechat autoreply <关键词>:<回复> [--duration 秒]` | 自动回复 |

### 通讯录与群聊

| 命令 | 说明 |
|------|------|
| `wechat contacts [关键词]` | 指定关键词时搜索微信的「联系人」和「最常使用」结果，精确匹配优先。省略关键词时只列出通讯录已加载的条目 |
| `wechat groups` | 列出通讯录分类和字母分组 |
| `wechat members <群名>` | 查看群成员 |
| `wechat groupinfo <群名>` | 群详情 |
| `wechat isgroup <名称>` | 判断是否为群聊 |

### 其他

| 命令 | 说明 |
|------|------|
| `wechat favorites` | 查看收藏 |
| `wechat gsearch <关键词>` | 全局搜索 |
| `wechat chatsearch <会话> [关键词]` | 在微信聊天记录窗口搜索，省略关键词时只打开窗口。终端只列出辅助功能能读取的匹配行 |
| `wechat tab <标签名>` | 切换微信标签页 |
| `wechat info <联系人>` | 查看联系人详情 |
| `wechat hide` | 隐藏微信窗口 |
| `wechat show` | 显示微信窗口 |
| `wechat msgaction <联系人>` | 消息操作菜单 |

### 全局选项

| 选项 | 说明 |
|------|------|
| `--json` | 所有输出以 JSON 格式返回（方便程序集成）|
| `--fresh` | 跳过缓存，强制从 UI 读取最新数据 |

## 技术细节

**核心原理**：通过 macOS Accessibility API 遍历微信的 UI 元素树（AXUIElement），读取文本、点击按钮、输入文字。

**缓存机制**：会话列表缓存 5 分钟（`/tmp/wechat-cli-cache.json`），避免每次都遍历 UI 树。用 `--fresh` 或 `refresh` 强制刷新。

**中文输入**：发送消息使用 `pbcopy` + 模拟 `Cmd+V` 粘贴方案，完美支持中文和 emoji（绕过 keystroke 不支持输入法的问题）。

**@ 功能**：群聊 @ 某人时，先输入 `@` 触发微信的联系人选择菜单，等待菜单出现后自动选择目标，再输入消息内容。

## 安装

```bash
# 克隆项目
git clone https://github.com/Birdywen/wechat-cli.git
cd wechat-cli

# 编译
swiftc Sources/main.swift -o wechat -framework Cocoa -framework ApplicationServices

# 放到 PATH 里（可选）
cp wechat /usr/local/bin/
```

## 前提条件

1. macOS（已在 macOS 15 Sequoia 上测试）
2. 微信 Mac 版已安装并登录
3. 终端需要「辅助功能」权限：系统设置 → 隐私与安全性 → 辅助功能 → 勾选你的终端 App

## 许可证

MIT

### macOS 12.7.6 与微信 4.2.2

当微信只提供系统窗口按钮时，CLI 会使用 Apple Vision 在内存中识别微信窗口。请给运行命令的终端授予辅助功能和屏幕录制权限，退出并重新打开终端。保持单个微信主窗口可见，在聊天页选中目标会话，建议使用默认布局。

```sh
./wechat status --json
./wechat list --json
./wechat read 文件传输助手 -n 1 --json
```

OCR 模式只支持这三个只读命令。列表只包含当前会话，无法统计未读数。读取按可见文字行计数，图片中文字、换行和调整过的输入框会影响结果。请先人工核对标题和内容。当明确读取文件传输助手时，如果当前标题不匹配，CLI 会尝试单击默认布局侧栏内唯一匹配的会话标题，并从新截图再次验证标题。请保持该会话在侧栏可见。其他会话需手动打开。OCR 模式不发送消息。旧版辅助功能路径仍然保留。

### 按版本部署到 LangBot

在目标 Mac 的 wechat-cli 仓库中执行以下命令。脚本核对系统与微信版本，编译当前分支并检查帮助命令，然后将桥接目录的 wechat 链接到编译结果。切换分支后需重新部署。

```bash
git switch macOS-12.7.6+WeChat-4.2.2
git pull --ff-only
./deploy.sh ~/wechat-langbot-docker
```
