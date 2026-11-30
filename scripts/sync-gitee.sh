#!/usr/bin/env bash
#
# 把 GitHub 上的 main 同步到 Gitee，并让**中文 README 做主页面**。
#
# 为什么需要这个脚本：GitHub 仓库面向英文读者（README.md 是英文），
# Gitee 面向国内读者（README.md 应该是中文）。同一个代码库两个入口，
# 只有 README 的主次不同。
#
# 用法：
#   GITEE_TOKEN=xxxx GITEE_USER=你的用户名 ./scripts/sync-gitee.sh
#
# 前置：Gitee 上已建好空仓库 livetether（不要勾选任何初始化文件）。
#
set -euo pipefail

: "${GITEE_USER:?需要 GITEE_USER（Gitee 用户名）}"
: "${GITEE_TOKEN:?需要 GITEE_TOKEN（Gitee 私人令牌，勾选 projects 权限）}"

REPO="${GITEE_REPO:-livetether}"
BRANCH="gitee-main"
REMOTE="gitee"

cd "$(dirname "$0")/.."

echo "==> 确保工作区干净"
if [ -n "$(git status --porcelain)" ]; then
  echo "工作区有未提交改动，先处理掉再同步"; git status --short; exit 1
fi

echo "==> 基于 origin/main 建一个只用于 Gitee 的分支：$BRANCH"
git fetch origin main --quiet
git checkout -B "$BRANCH" origin/main --quiet

echo "==> 交换 README：中文 → README.md，英文 → README.en.md"
if [ -f README.zh.md ]; then
  en_tmp="$(mktemp)"
  cp README.md "$en_tmp"            # 原文（英文）
  cp README.zh.md README.md         # 中文成为主 README
  mv "$en_tmp" README.en.md
  git rm --quiet README.zh.md
fi

# 中文主 README 里的语言切换行指向英文文件
if grep -q "\[English\](README.md) | 中文" README.md 2>/dev/null; then
  sed -i '' 's|\[English\](README.md) | [English](README.en.md) |' README.md
fi

echo "==> 提交（只存在于该分支，不影响 main）"
git add -A
if ! git diff --cached --quiet; then
  git commit --quiet -m "docs: Chinese-first README for Gitee mirror"
fi

echo "==> 推送"
if ! git remote get-url "$REMOTE" >/dev/null 2>&1; then
  git remote add "$REMOTE" "https://${GITEE_USER}:${GITEE_TOKEN}@gitee.com/${GITEE_USER}/${REPO}.git"
else
  git remote set-url "$REMOTE" "https://${GITEE_USER}:${GITEE_TOKEN}@gitee.com/${GITEE_USER}/${REPO}.git"
fi

git push --force "$REMOTE" "$BRANCH:master"

echo "==> 回到 main"
git checkout main --quiet

echo "完成：https://gitee.com/${GITEE_USER}/${REPO}"
echo "提示：远程地址里带了令牌，脚本每次会覆盖；不要把带令牌的 remote 写进任何提交。"