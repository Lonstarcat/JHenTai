# Enhanced release builds

## 版本号与正式构建

以 `pubspec.yaml` 的 `MAJOR.MINOR.PATCH+BUILD` 为源，关于页面使用同步的
`AppIdentity.releaseVersion`。文件名、增强版标签和关于页面末尾加 `e`；原生版本字段不加。
升级从已发布的 `8.0.18+341` 起算，不从 0 或 1 重新编号。

| 变更类型 | 命令参数 | 规则 |
| --- | --- | --- |
| 不兼容变更或重大更新 | `major` | MAJOR +1，MINOR、PATCH 归零 |
| 向后兼容的新功能 | `minor` | MINOR +1，PATCH 归零 |
| 修复或小幅改进 | `patch` | PATCH +1 |
| 仅准备新一轮正式构建 | `build` | 保持 MAJOR.MINOR.PATCH 不变 |

准备一版时，在同步到 `origin/feature/enhanced` 的 `feature/enhanced` 上执行一次工具。
下面以新增功能为例：

```sh
python3 tool/ci/release.py bump-version minor --dry-run
python3 tool/ci/release.py bump-version minor
python3 tool/ci/release.py version
```

四种类型都会将 BUILD 自动加 1；即使 MAJOR 变化也不重置。工具检查远端分支和现有增强版标签的最高 BUILD，遇到远端已变更、基准落后、版本文件已经改动或越界时会停止。它只修改版本来源及关于页面的镜像，不提交、不打标签，也不发布。

核对差异后，把两处版本与发布所含的功能一起提交，正常推送至 `origin/feature/enhanced`。
正式分发前必须先使用该分支上的版本提交作为唯一编号记录：多人准备时，如果正常推送因远端变化被拒绝，应从远端最新版本重新准备，不允许强推复用编号。所有平台按该提交构建，不分别递增。测试构建、工作流重跑和同一提交补建其他平台都复用该版本号；为新的正式构建重新分配编号才递增。即使上一次正式构建失败或未发布，也不回退已推送的 BUILD。

Android 的 `versionName` 是 `MAJOR.MINOR.PATCH`。按 ABI 拆包时，Flutter 将 BUILD 与 ABI 偏移相加：ARMv7 `1000 + BUILD`、ARM64 `2000 + BUILD`、x64 `4000 + BUILD`；保留现有映射以支持覆盖升级。iOS/macOS 的版本及构建字段分别为 `MAJOR.MINOR.PATCH` 和 `BUILD`；Windows 的文件和产品版本字段为 `MAJOR.MINOR.PATCH.BUILD`。工具将 BUILD 限定为 `1–999`，避免 ABI 分段重叠；接近上限时应规划兼容迁移，不能归零再用。Windows 的每段不得超过 65535。

## 当前构建与发布流程

A normal push to `feature/enhanced` builds **Windows x64 and Linux x64/arm64 only**.
Android, macOS and iOS packages can be built locally from the same source revision.
Manual **Build All Platforms Release** runs default to `targets: windows-linux`;
choose `targets: all` explicitly to build every platform in Actions without creating a Release.
All builds use Flutter 3.44.8 stable and the following release formats:

| Target | Artifact |
| --- | --- |
| Android | Signed armeabi-v7a, arm64-v8a and x64 APKs |
| Windows | x64 ZIP, with application files directly inside (no nested ZIP) |
| macOS | Universal DMG, macOS 12+, ad-hoc signed, not notarized |
| iOS | Unsigned IPA, iOS 15+, requires user-provided signing for installation |
| Linux | x64 and arm64 DEB packages |

Filenames append `e` to the `pubspec.yaml` version. Installation identity remains
`com.lonstarcat.jhentai`. Android keeps the existing release signing identity;
this workflow does not switch to a debug key.

Only Android needs repository Secrets `ANDROID_KEYSTORE_BASE64` and
`ANDROID_KEY_PROPERTIES`. Supply plain Base64 of the keystore (line wrapping is
allowed) and Java-properties text containing `storePassword`, `keyPassword`,
`keyAlias`, and the correct `storeType`. The workflow replaces `storeFile` with
an ephemeral runner path. Values are never printed. Signing material is removed
after the build, including when compilation fails; no signing files are uploaded.

Artifacts are retained for seven days. Windows uploads the package directory so
GitHub creates a single downloadable ZIP; other jobs upload only explicit
APK/DMG/IPA/DEB files. No source snapshots, account databases, credentials, logs
or caches are included. Build jobs use read-only repository permissions.

## 在推送时生成 Release 草稿

1. 用版本工具为同一份源码分配新构建号。提交中加入
   `changelog/v<version>e.md`，内容即为 Release 的公告正文。
2. 将该发布提交的标题设为 `release: draft v<version>e`（例如
   `release: draft v8.1.0+343e`），正常推送到 `origin/feature/enhanced`。
   标题中的版本必须与 `pubspec.yaml` 和关于页面一致。
3. 只对该推送构建全部平台。所有构建成功后，工作流收齐同次运行的
   8 个安装包，将 Windows 应用目录打成单层 ZIP，生成 `SHA256SUMS`，
   并以该提交为目标创建 Release **草稿**。

仅最后的草稿任务有写入 Release 的权限。缺包、版本标签已被占用、
草稿指向不同提交或 Release 已公开时会停止；同一提交的完整草稿不会重复创建。
若上传中途失败导致草稿不完整，检查该草稿后再决定如何处理，不会自动覆盖已有附件。
工作流不会公开发布、主动推送 Git 标签或修改更新源。

The older `build_publish.yml` remains separate. Its current trigger is a
`master` push; the legacy tag trigger remains paused. This workflow does not run
on an enhanced-branch push. Do not create a version tag just to start a build.

Local helper checks: `python3 -m unittest discover -s tool/ci -p 'test_*.py'`.
No real keystore or comic library is used by these tests.
