# 絮语（Xuyu）

一个原生 SwiftUI 的多引擎个人 AI 智能体工作台，iOS 26 上使用液态玻璃（Liquid Glass），iOS 17–18 自动退回毛玻璃。

- 连接自己服务器上的絮语后端（Codex SDK + Claude Agent SDK 双引擎，多账号物理隔离）；模型接口和密钥统一托管在服务器上
- 访问令牌只存在手机钥匙串里，代码和仓库里没有任何密钥；「设置 › 服务器与高级」里可修改后端地址
- 支持云端多账号同步、无边框内联双向 HTML/SVG 工件、自定义 MCP（含 OAuth 2.1）、内置云浏览器、定时任务、Bark 后台推送、右侧临时对话与 LaTeX 数学公式

## 编译

没有 Mac 也可以：每次推送到 `main`，GitHub Actions 会在 macOS 机器上用 Xcode 26 编译出未签名的 `Xuyu.ipa`，
并发布到 Releases，同时生成 SideStore 源文件 `source.json`。

## 用 SideStore 安装和更新

源地址（在 SideStore 的「Sources」里添加，国内不用代理也能下载）：

```
https://xuyu.laiapi.cn:8443/source.json
```

这是服务器上的镜像：服务器每 5 分钟检查一次最新的 Release，有新版本就把 ipa、图标和源文件同步过去。
海外也可以直接用 GitHub 上的源：
`https://github.com/laishengkai20050204/Xuyu-iOS/releases/latest/download/source.json`

本地开发：`brew install xcodegen && xcodegen generate`，再用 Xcode 打开 `Xuyu.xcodeproj`。
