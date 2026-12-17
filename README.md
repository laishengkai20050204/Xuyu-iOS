# 絮语（Xuyu）

一个原生 SwiftUI 的 AI 聊天 App，iOS 26 上使用液态玻璃（Liquid Glass），iOS 17–18 自动退回毛玻璃。

- 连接自己服务器上的絮语后端（OpenAI 兼容的 `/v1/chat/completions`，流式输出）；模型接口和密钥都配在服务器上，App 里只填一个访问密码，模型列表从后端自动读取
- 访问密码只存在手机钥匙串里，代码和仓库里没有任何密钥；「设置 › 高级」里可以改后端地址
- 对话只保存在手机本地
- 支持语音输入（中文）、思考过程显示、代码块复制、重新生成、历史搜索

## 编译

没有 Mac 也可以：每次推送到 `main`，GitHub Actions 会在 macOS 机器上用 Xcode 26 编译出未签名的 `Xuyu.ipa`，
并发布到 Releases，同时生成 SideStore 源文件 `source.json`。

## 用 SideStore 安装和更新

源地址（在 SideStore 的「Sources」里添加，国内不用代理也能下载）：

```
https://rakazo.laiapi.cn:8443/xuyu/source.json
```

这是服务器上的镜像：服务器每 5 分钟检查一次最新的 Release，有新版本就把 ipa、图标和源文件同步过去。
海外也可以直接用 GitHub 上的源：
`https://github.com/laishengkai20050204/Xuyu-iOS/releases/latest/download/source.json`

本地开发：`brew install xcodegen && xcodegen generate`，再用 Xcode 打开 `Xuyu.xcodeproj`。
