# WeChat CLI

**用终端控制微信的命令行工具**

> 基于 macOS Accessibility API（无障碍接口），零注入、零逆向、零破解。
> 纯粹通过读取和操作 UI 元素来实现所有功能。

## 为什么做这个？

微信没有开放 API，但 macOS 的 Accessibility API 可以读取任何应用的 UI 树。
这意味着：不需要抓包、不需要逆向、不需要注入 dylib——只要微信窗口在运行，你就能用命令行完全控制它。

2322 行 Swift，一个文件，编译成一个二进制，没有任何依赖。

## 功能一览

### 会话管理

| 命令 | 说明 |
|------|------|
| `wechat list` | 列出所有会话 |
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
| `wechat export <联系人>` | 导出为文件 |
| `wechat quote <联系人> <消息>` | 引用回复 |
| `wechat at <联系人> <@某人> <消息>` | 群聊 @ 某人 |
| `wechat forward <联系人>` | 转发消息 |

### 多媒体

| 命令 | 说明 |
|------|------|
| `wechat sendimg <联系人> <图片路径>` | 发送图片 |
| `wechat sendfile <联系人> <文件路径>` | 发送文件 |
| `wechat sticker <联系人>` | 发送表情 |
| `wechat screenshot <联系人>` | 截图发送 |
| `wechat call <联系人>` | 发起通话 |

### 监控与自动化

| 命令 | 说明 |
|------|------|
| `wechat monitor <联系人>` | 实时监控某人消息 |
| `wechat watch [秒]` | 监控所有会话变化（默认 5 秒）|
| `wechat autoreply <联系人>` | 自动回复 |

### 通讯录与群聊

| 命令 | 说明 |
|------|------|
| `wechat contacts [关键词]` | 查看通讯录 |
| `wechat groups` | 列出所有群聊 |
| `wechat members <群名>` | 查看群成员 |
| `wechat groupinfo <群名>` | 群详情 |
| `wechat isgroup <名称>` | 判断是否为群聊 |

### 其他

| 命令 | 说明 |
|------|------|
| `wechat favorites` | 查看收藏 |
| `wechat gsearch <关键词>` | 全局搜索 |
| `wechat chatsearch <联系人> <关键词>` | 会话内搜索 |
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
