# Publishing this repo

Notes for the maintainer. Nothing here is needed to build the app.

## 1. Create the remote

Create an empty repository on GitHub (no README, no .gitignore, no license —
this repo already has all three). Suggested:

* name: `livetether`
* description: `Fujifilm X-series → iPhone over USB-C: tethered capture, Live Photo synthesis, and in-camera RAW film simulation`
* visibility: public
* topics: `fujifilm`, `ios`, `swiftui`, `live-photo`, `tethering`, `ptp`, `imagecapturecore`, `raw`, `camera`

## 2. Push

```bash
cd FujiLive-src

# 提交身份（只是建议；用你自己的名字/邮箱更像正常的开源项目）
git config user.name  "Your Name"
git config user.email "you@example.com"

# 让历史里的提交作者也统一（当前提交用的是占位身份 LiveTether <noreply@example.com>）
# 可选：如果希望公开历史里显示你本人，重写作者信息：
#   git rebase -r --root --exec 'git commit --amend --no-edit --reset-author'

git remote add origin git@github.com:<your-account>/livetether.git
git branch -M main
git push -u origin main
```

Then tag the first release:

```bash
git tag -a v0.1.0 -m "First public release: USB-C tethering + in-camera RAW film simulation"
git push origin v0.1.0
```

## 3. Repository settings worth turning on

| Setting | Why |
|---|---|
| Releases → draft `v0.1.0` with the screenshots | Gives visitors something to look at without building |
| Issues → enable, add labels `compatibility`, `bug`, `firmware` | Compatibility reports are the main contribution you want |
| Discussions (optional) | Recipes / show-and-tell |
| Actions | Already configured in `.github/workflows/ci.yml`; the badge appears after the first push |
| Pin the CI badge in README | `[![CI](.../actions/workflows/ci.yml/badge.svg)](...)` |

## 4. Posting it (where the audience actually is)

Order matters — post where Fujifilm shooters are, not where Swift devs are.

| Place | Angle |
|---|---|
| r/fujifilm | "Official app is Wi-Fi only; I built a USB-C tether for iPhone that turns every shot into a Live Photo" |
| DPReview Fujifilm forum | Technical, mention the in-camera RAW conversion |
| 小红书 / 微博 (Fujifilm hashtags) | Short video: press camera shutter → Live Photo appears in Photos |
| V2EX · 分享创造 | Chinese tech audience, mention the PTP reverse engineering |
| Hacker News | Only if framed as the story: "An iPhone app that makes a camera render its own RAW files" — needs the PTP details in the README |

## 5. What will happen next (be ready)

* People will ask about bodies other than the X-M5 → ask for `body / firmware / USB mode / protocol log`.
* Firmware updates may break conversion → keep the protocol log export easy to find.
* Someone will ask for App Store distribution → that needs a reviewable justification for the reverse-engineered protocol; the honest answer is "source only for now".

## 6. Do not

* Do not add vendor logos or the wordmark art back into the repo.
* Do not rename the project back to anything containing `Fuji` — it's a registered trademark; descriptive mentions in the README are fine, product names are not.
* Do not commit `DerivedData/`, `.ipa`, `.xcarchive`, or personal provisioning profiles (all are in `.gitignore`).