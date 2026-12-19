#!/usr/bin/env python3

from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[2]
NOTES_DIR = REPO_ROOT / ".github" / "release-notes"
OUTPUT_PATH = REPO_ROOT / "release_body.md"
DOWNLOAD_VARIANTS = [
    ("Moonlight-macOS-Enhanced-arm64.dmg", "Apple Silicon，推荐 / recommended"),
    ("Moonlight-macOS-Enhanced-universal.dmg", "arm64 + x86_64"),
    ("Moonlight-macOS-Enhanced-x86_64.dmg", "交叉编译 / cross-compiled"),
]

TYPE_TO_ZH = {
    "feat": "新增",
    "fix": "修复",
    "docs": "文档",
    "refactor": "重构",
    "perf": "优化",
    "test": "测试",
    "ci": "持续集成",
    "build": "构建",
    "chore": "维护",
    "style": "样式",
}

PHRASE_REPLACEMENTS = [
    ("configurable stream shortcuts", "可配置串流快捷键"),
    ("stream shortcuts", "串流快捷键"),
    ("release guidance", "发布说明"),
    ("install docs", "安装说明"),
    ("shortcut reference", "快捷键说明"),
    ("stream diagnostics", "串流诊断"),
    ("display UX", "显示体验"),
    ("display", "显示"),
    ("input", "输入处理"),
    ("README", "README"),
    ("release notes", "Release Notes"),
    ("startup", "启动流程"),
    ("shortcuts", "快捷键"),
    ("mouse", "鼠标"),
    ("trackpad", "触控板"),
    ("overlay", "性能浮窗"),
    ("resolution", "分辨率"),
    ("reconnect", "重连"),
    ("stream", "串流"),
    ("guidance", "说明"),
    ("guides", "说明"),
    ("macOS", "macOS"),
]


def run_git(*args: str) -> str:
    result = subprocess.run(
        ["git", *args],
        cwd=REPO_ROOT,
        check=True,
        capture_output=True,
        text=True,
    )
    return result.stdout.strip()


def get_previous_tag(current_tag: str) -> str | None:
    tags = [line.strip() for line in run_git("tag", "--sort=-v:refname").splitlines() if line.strip()]
    for tag in tags:
        if tag != current_tag and tag.startswith("v"):
            return tag
    return None


def parse_subject(subject: str) -> tuple[str | None, str | None, str]:
    match = re.match(r"^(?P<type>[a-z]+)(?:\((?P<scope>[^)]+)\))?!?: (?P<desc>.+)$", subject)
    if not match:
        return None, None, subject.strip()
    return match.group("type"), match.group("scope"), match.group("desc").strip()


def title_case_english(text: str) -> str:
    text = text.strip().rstrip(".")
    if not text:
        return text
    return text[0].upper() + text[1:]


def to_chinese_fragment(text: str) -> str:
    converted = text.strip().rstrip(".")
    for source, target in PHRASE_REPLACEMENTS:
        converted = re.sub(source, target, converted, flags=re.IGNORECASE)
    converted = converted.replace(" and ", "，并")
    converted = converted.replace(" with ", "，并包含")
    converted = converted.replace(" for ", "，面向")
    return converted


def build_fallback_highlights(current_tag: str, previous_tag: str | None) -> str:
    revision_range = f"{previous_tag}..{current_tag}" if previous_tag else current_tag
    subjects = [line.strip() for line in run_git("log", "--no-merges", "--format=%s", revision_range).splitlines() if line.strip()]

    lines: list[str] = ["### Highlights | 更新内容", ""]

    if not subjects:
        lines.extend([
            "- 本次版本已发布，完整改动请查看下方的版本对比链接。",
            "  This release is published; please use the compare link below for the full change list.",
        ])
        return "\n".join(lines)

    for subject in subjects:
        commit_type, scope, desc = parse_subject(subject)
        zh_prefix = TYPE_TO_ZH.get(commit_type or "", "更新")
        zh_desc = to_chinese_fragment(desc)
        en_desc = title_case_english(desc)

        if scope:
            lines.append(f"- {zh_prefix}（{scope}）：{zh_desc}。")
            lines.append(f"  {en_desc} for {scope}.")
        else:
            lines.append(f"- {zh_prefix}：{zh_desc}。")
            lines.append(f"  {en_desc}.")

    return "\n".join(lines)


def load_highlights(version: str, previous_tag: str | None) -> str:
    notes_path = NOTES_DIR / f"{version}.md"
    if notes_path.exists():
        return notes_path.read_text(encoding="utf-8").strip()

    template_path = NOTES_DIR / "TEMPLATE.md"
    template_hint = f" You can start from {template_path.relative_to(REPO_ROOT)}." if template_path.exists() else ""
    raise SystemExit(
        f"Missing curated release notes: {notes_path.relative_to(REPO_ROOT)}."
        f"{template_hint} Automatic commit-subject fallbacks are disabled to keep release notes user-friendly."
    )


def build_body(version: str) -> str:
    previous_tag = get_previous_tag(version)
    repo = os.environ.get("GITHUB_REPOSITORY", "opsbsligm/moonlight-macos-enhanced")
    compare_url = f"https://github.com/{repo}/compare/{previous_tag}...{version}" if previous_tag else f"https://github.com/{repo}/releases/tag/{version}"
    highlights = load_highlights(version, previous_tag)

    lines = [
        f"## Moonlight for macOS Enhanced {version}",
        "",
        highlights,
        "",
        "### 下载 | Download · macOS 27.0+",
    ]

    for dmg_name, description in DOWNLOAD_VARIANTS:
        lines.append(f"- `{dmg_name}` — {description}")

    lines.extend([
        "",
        "所有镜像都要求 macOS 27.0 或更高版本。包含 x86_64 架构不代表支持 Intel Mac。",
        "All images require macOS 27.0 or newer. An x86_64 slice does not imply Intel Mac support.",
        "",
        "### 校验与安装 | Verify and install",
        "将 DMG 和同名 `.sha256` 下载到同一目录，在该目录校验（以 arm64 为例）：",
        "Download the DMG and its `.sha256` to the same folder. In that folder, verify the download (arm64 example):",
        "```bash",
        f"shasum -a 256 -c {DOWNLOAD_VARIANTS[0][0]}.sha256",
        "```",
        "- 校验失败请勿安装。确认来源并看到 `OK` 后，退出增强版，把 `MoonlightEnhanced.app` 拖入“应用程序”。保留原版 `Moonlight.app`。",
        "  Stop if verification fails. Once you trust the source and see `OK`, quit the enhanced client and drag `MoonlightEnhanced.app` into Applications. Keep the original `Moonlight.app`.",
        "- 本包为临时签名，未经 Apple 公证。系统可能阻止运行。校验和不能替代开发者身份验证。",
        "  This build is ad-hoc signed, not notarized. macOS may block it. A checksum does not verify the developer's identity.",
        "",
        "### Full Changelog | 完整变更",
    ])

    if previous_tag:
        lines.append(f"- 对比 `{previous_tag}` 与 `{version}`：[{previous_tag}...{version}]({compare_url})")
        lines.append(f"  Compare `{previous_tag}` and `{version}`: [{previous_tag}...{version}]({compare_url})")
    else:
        lines.append(f"- 查看当前版本发布页：[{version}]({compare_url})")
        lines.append(f"  View the current release page: [{version}]({compare_url})")

    return "\n".join(lines).strip() + "\n"


def main() -> None:
    version = os.environ.get("VERSION", "").strip()
    if not version:
        raise SystemExit("VERSION environment variable is required")

    OUTPUT_PATH.write_text(build_body(version), encoding="utf-8")


if __name__ == "__main__":
    main()
