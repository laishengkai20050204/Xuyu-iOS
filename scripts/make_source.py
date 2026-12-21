#!/usr/bin/env python3
"""生成 SideStore / AltStore 格式的源文件（source.json）。"""
import argparse
import datetime
import json

p = argparse.ArgumentParser()
p.add_argument("--repo", required=True)
p.add_argument("--tag", required=True)
p.add_argument("--version", required=True)
p.add_argument("--build", required=True)
p.add_argument("--size", type=int, required=True)
p.add_argument("--min-os", required=True)
p.add_argument("--bundle-id", required=True)
p.add_argument("--commit-msg", default="")
p.add_argument("--out", required=True)
p.add_argument("--download-base", default="",
               help="国内镜像地址（服务器上的 /xuyu 目录）；留空就用 GitHub 地址")
a = p.parse_args()

base = f"https://github.com/{a.repo}"
raw = f"https://raw.githubusercontent.com/{a.repo}/main"
if a.download_base:
    mirror = a.download_base.rstrip("/")
    icon = f"{mirror}/icon.png"
    ipa = f"{mirror}/Xuyu-{a.build}.ipa"
else:
    icon = f"{raw}/Xuyu/Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png"
    ipa = f"{base}/releases/download/{a.tag}/Xuyu.ipa"
now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat()
notes = a.commit_msg or f"构建 {a.build}"
desc = "一个简洁的 AI 聊天 App，连接任何 OpenAI 兼容接口。对话只保存在手机上。"

version = {
    "version": a.version,
    "buildVersion": a.build,
    "date": now,
    "localizedDescription": notes,
    "downloadURL": ipa,
    "size": a.size,
    "minOSVersion": a.min_os,
}

source = {
    "name": "絮语",
    "identifier": "app.xuyu.source",
    "subtitle": "絮语的更新源",
    "description": desc,
    "iconURL": icon,
    "website": base,
    "tintColor": "#2D5288",
    "apps": [
        {
            # 用英文名：SideStore 会拿它注册 App ID，苹果不接受中文
            "name": "Xuyu",
            "bundleIdentifier": a.bundle_id,
            "developerName": "絮语",
            "subtitle": "絮语 · AI 聊天",
            "localizedDescription": desc,
            "iconURL": icon,
            "tintColor": "#2D5288",
            "category": "utilities",
            "screenshots": [],
            "versions": [version],
            # 旧版 SideStore / AltStore 读取的字段
            "version": a.version,
            "versionDate": now,
            "versionDescription": notes,
            "downloadURL": ipa,
            "size": a.size,
            "appPermissions": {
                "entitlements": [],
                "privacy": {
                    "NSMicrophoneUsageDescription": "用麦克风把你说的话转成文字发给 AI。",
                    "NSSpeechRecognitionUsageDescription": "把你说的话识别成文字，填进输入框。",
                },
            },
        }
    ],
    "news": [],
}

with open(a.out, "w", encoding="utf-8") as f:
    json.dump(source, f, ensure_ascii=False, indent=2)
