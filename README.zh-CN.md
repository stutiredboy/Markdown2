<div align="center">
  <h1>Markdown2</h1>
  <p><strong>Markdown Editor Too</strong> — 轻量级 macOS 原生 Markdown 编辑器 & 阅读器</p>
  <p>[中文] <a href="README.md">[English]</a></p>

  <p>
    <a href="https://github.com/stutiredboy/md2/stargazers"><img src="https://img.shields.io/github/stars/stutiredboy/md2?style=social" alt="GitHub stars"></a>
    <a href="https://github.com/stutiredboy/md2/blob/main/LICENSE"><img src="https://img.shields.io/github/license/stutiredboy/md2" alt="License"></a>
    <a href="https://github.com/stutiredboy/md2/releases"><img src="https://img.shields.io/github/v/release/stutiredboy/md2" alt="Latest release"></a>
  </p>

  <p>受 Typora 极简写作体验启发，Markdown2 在一个紧凑的原生 macOS 应用中保留了无干扰的写作流程。使用 SwiftUI + AppKit 构建。</p>
</div>

## 功能

- **三种呈现模式** — 「编写」「阅读」和「双栏」（分栏编辑 + 实时预览）。
- **原生 AppKit 文本编辑**，附带轻量 Markdown 样式。
- **Markdown 感知编辑** — 回车续写列表、任务项和引用，空项回车退出；`Shift+Return` 按内容列软换行，`Tab` / `Shift+Tab` 调整列表层级。括号、引号和反引号自动配对，支持跳过闭合符号与成对退格。
- **段落与格式快捷操作** — 可将多行文字转换为引用、有序列表、无序列表或任务列表。按 `⌥⌘K` 切换行内代码，`⇧⌘X` 切换删除线，`⌥⌘B` 插入公式块。详见[快捷键与选区规则](Docs/MarkdownEditing.md)。
- **源码表格编辑** — 在支持的顶层表格中，用 `Tab` / `Shift+Tab` 切换单元格，在末格按 Tab 新增一行。「格式 > 表格操作」支持增删行列，保留既有单元格文字和对齐方式，每次修改可一步撤销。
- **显式粘贴** — 在「编辑」中选择粘贴为纯文本（`Option+Shift+Cmd+V`）、将支持的 HTML/RTF 转为 Markdown，或将 TSV 粘贴为表格。普通 `Cmd+V` 保持原有行为。富文本转换不加载剪贴板中的资源；不支持的内容仅在可安全插入的位置回退为字面文字，并明确提示。详见[粘贴规则与限制](Docs/MarkdownEditing.md#explicit-paste)。
- **实时渲染 HTML** 阅读模式。
- **在预览中编辑公式** — 对独占一行的 `$$…$$` 公式选择「编辑公式…」，在原生面板中修改 TeX 后应用。其他形式的公式可[回到源码编辑](Docs/MarkdownEditing.md#edit-a-formula-from-preview)。
- **大纲侧边栏**，由标题自动生成，并根据编辑、预览或双栏中顶部可见的源码行跟随当前章节。
- **文档恢复与原格式保存**：跟随 Finder 改名/移动，保留编码、BOM 和换行符；停止输入 5 秒或连续编辑 30 秒后自动保存，直接启动应用时恢复窗口与未命名草稿。指定打开文件时只恢复该文件的草稿，其他恢复记录继续保留。明确关闭窗口仍确认未保存更改。详见[文件生命周期](Docs/DocumentLifecycle.md)。
- **创建副本** — 将当前编辑文本保存为原稿同目录下的新 Markdown 文件，保留编码和换行符，并可独立打开。原稿保留自己的编辑状态与撤销记录。副本共享现有附件，不复制附件文件。
- **本地历史版本** — 在「文件 → 浏览本地历史版本…」中按时间查看磁盘版本，将所选版本恢复为同目录下的独立文件。副本保留原始字节，并共享目录中的现有附件。可在设置中停用记录或删除历史。详见[保留期限与文件身份](Docs/DocumentLifecycle.md#本地历史版本)。
- **重新打开关闭的文件** — 按 `⇧⌘T` 重新打开上一个手动关闭的文件，连续按可按关闭顺序倒退，最多保留本次运行中的 20 个文件路径。清空最近使用记录会同时清空此列表。未命名文档和已放弃的修改不会恢复。
- **多窗口支持** — 每个文档在独立窗口中打开；从 Finder 或打开面板打开文件时，会复用尚未编辑的空白窗口。
- **文件夹浏览与快速打开** — 选择「文件 → 打开文件夹…」（`⇧⌘O`）在文档侧栏浏览 Markdown 文件树。单击文件，或在文件树中按 ↑ / ↓，可在同一个标签页中切换预览。点击「保留此文档 ↵」、按回车或编辑当前预览，再选其他文件时，该文档都会保留。按 `⇧⌘P` 输入文件名或相对路径即可定位文件。点击侧栏路径旁的星标收藏当前文件夹，重启后可从「文件 → 收藏的文件夹」直接打开。详见[文件夹工作流](Docs/FolderWorkflow.md)。
- **文档状态栏**在阅读时显示字数和预计阅读时间，在编辑时显示光标行列和选区统计。每个汉字计 1 字，其余文字按词计数。点开「文档信息」可查看完整路径、编码和换行格式。
- **缩放与排版** — 支持 `⌘+` / `⌘=`、`⌘−` 和 `⌥⌘0`，设置中可分别选择编辑、阅读字体，调整基础字号及四档阅读宽度。预览默认宽度为 800px，显示偏好会持久保存，不影响导出。详见[阅读设置](Docs/ReadingPreferences.md)。
- **丰富的 Markdown 渲染** — 标题、段落、强调、链接、图片、引用、分隔线、有序/无序/任务列表、表格、围栏代码（带语法高亮）、YAML front matter 及 `[TOC]`。
- **预览表格列宽** — 在「阅读」或「双栏」的预览中拖动表头边界调整列宽，双击边界恢复整张表的自动布局。详见[列宽用法与限制](Docs/ReadingPreferences.md#table-column-widths)。
- **数学公式** — 行内 `$...$` 与独占一行的 `$$...$$` TeX 公式，使用内置 [KaTeX](https://katex.org/) 离线渲染（无需联网），并内置 mhchem 扩展以支持化学式（`\ce{...}`）。
- **图表** — `mermaid`、`flow`（[flowchart.js](https://flowchart.js.org/)）与 `sequence`（[js-sequence-diagrams](https://bramp.github.io/js-sequence-diagrams/)）代码块，使用内置引擎离线渲染（无需联网）。
- **脚注** — 阅读或双栏时，将鼠标停在脚注标号上或用键盘聚焦即可查看摘要，按 Esc 收起，点击仍可跳转到完整脚注。`[^id]` 行内引用渲染为编号上标链接；`[^id]: 文本` 定义收集至文末脚注区并附带反向链接。支持命名标签、多行定义、重复引用，未定义标签保留为原文。离线渲染，明暗模式均可阅读。
- **可携带的图片附件** — 粘贴截图、拖入或粘贴图片文件，默认复制到相对于文档的附件文件夹（默认 `assets/`）；设置中也可选择链接图片原位置。“收集本地图片”会收集可安全识别的 Markdown 图片引用，并报告缺失、无效和不支持的资源，详见[收集范围](Docs/PortableAttachments.md)。可用 Pandoc 风格的 `{width=480}` / `{width=320 height=180}` 属性控制尺寸；本地图片缺失时预览中会显示明确的损坏占位提示。
- **导出与打印** — 将渲染后的文档导出为分页 PDF（含可导航的标题大纲/书签树），或直接打印。可配置的**导出预设**控制页面大小（A4 / Letter / Legal）、方向（纵向 / 横向）、页边距（正常 / 窄 / 宽 / 无，或自定义），以及可选的页码与页眉/页脚文本（支持 `{title}`、`{date}`、`{page}`、`{pageCount}` 占位符）——默认仍为 A4 纵向窄边距，保持原有输出不变。导出与打印结果中的图表与预览一致。
- **远程图片控制** — 默认阻止文档自动加载远程资源。可明确允许当前文档窗口在本次会话中加载 HTTP(S) 图片，并随时撤销；预览、PDF 和打印共用这一许可，远程脚本、样式、字体等其他资源仍被阻止。详见[资源策略与导出边界](Docs/RemoteResources.md)。
- **导出为 HTML** — 导出离线 `.html` 文件，包含内置样式、数学/图表引擎及经过验证的内嵌图片。远程图片和无法嵌入的图片变为可读占位，并在导出后提示；即使预览允许联网，HTML 也不继承许可。图表生成的图片会被省略，受支持的矢量样式保留。
- **导出为 DOCX 或 EPUB** — 安装 Pandoc 后，通过「文件 → 导出到」转换当前 Markdown，包括尚未保存的编辑。Pandoc 使用自己的排版和语法规则，转换期间禁止访问网络。详见[安装方法、转换限制与阅读器行为](Docs/RemoteResources.md#export-to-docx-or-epub)。
- **快捷模式切换** — 编辑模式按 `Esc` 切换到预览，也可从工具栏选择「双栏」同时查看源码和预览。在预览里 `⌘` 双击一段文字，或右键选择「在源码中编辑此段」，即可定位到对应的源码段落。隐藏预览行号时也可使用。
- **双向滚动同步** — 在双栏模式下，滚动任一窗格，另一侧会对齐到相同内容。点击当前窗口工具栏的「暂停同步滚动」，边看右侧表格边在左侧写总结。恢复后，另一侧会对齐到你最后操作的位置。
- **精确查找与替换** — 编辑器和预览支持区分大小写和整词查找。在源码编辑器中启用**正则表达式**，即可按表达式查找并在替换内容中引用捕获组。源码替换可限定在锁定的选区内，显示范围与数量，全部替换可一次撤销。关闭查找栏后，`Cmd+G` / `Shift+Cmd+G` 继续上次查询。详见[匹配与选区规则](Docs/MarkdownEditing.md#find-and-replace)。
- **专注模式** — 按 `F8` 或选择「模式 → 专注模式」，淡化光标所在源码行或选区之外的文字。可与打字机滚动同时使用。打开源码查找栏时，全文暂时恢复正常显示。
- **打字机滚动** — 在「模式 → 打字机滚动」开启后，键入或用键盘移动源码光标时，光标会尽量保持在视口中央。将指针停在工具栏的模式选择器上，可以查看当前快捷键。
- **行号** — 可选择在编辑模式、预览模式或两者中显示源码行号。编辑模式在正文左侧的行号栏中标注每一行（软换行的行只标注一次）；预览模式在每个渲染块以及跨多行的列表项左侧显示其起始源码行号，因此阅读时看到的行号就是在编辑器中要打开的行。点击行号即可选中该行：在编辑模式的行号栏中点击（按住 Shift 点击或拖动可选中多行）；在预览中点击，双栏模式会在旁边的编辑器中选中该行，预览模式会切换到编辑器并选中该行。两种范围都可在工具栏或设置中开关；行号不会出现在导出的 PDF、打印或 HTML 中。
- **应用设置** 支持语言、默认打开模式（编辑 / 双栏 / 预览）、默认大纲可见性、行号（编辑与预览），以及导出预设（页面大小、方向、页边距、页码、页眉/页脚）。
- 打包时为 `.md`、`.markdown`、`.mdown` 和 `.mkd` 文件声明 **Markdown 文件关联**。纯文本可通过 Finder 的「打开方式」打开。

打开[中文练习稿](Examples/WritingWorkflow.zh-CN.md)可以试用专注模式、段落转换、脚注预览和格式快捷键。详见[写作优化验收记录](Docs/Plans/typora-writing/RESULTS.zh-CN.md)和 [Markdown/Typora 支持矩阵](Docs/MarkdownSupport.md)。

「格式」「段落」菜单提供 `Cmd+B` 粗体、`Cmd+I` 斜体、`Cmd+K` 链接（可读取剪贴板 URL）、`Option+Cmd+1–6` 标题、`Cmd+0` 正文、`Option+Cmd+C` 代码块和 `Option+Cmd+T` 表格。编辑、预览、双栏的默认快捷键分别为 `Ctrl+Cmd+1/2/3`。行为说明与回归测试见 [Markdown 感知编辑](Docs/MarkdownEditing.md)。

## 安装

正式版磁盘映像需要搭载 Apple 芯片并运行 macOS 26.0 或更高版本的 Mac。新包不再支持 macOS 15。

从 [Releases](https://github.com/stutiredboy/Markdown2/releases) 下载最新的 `Markdown2-*.dmg`。打开磁盘映像，将 `Markdown2.app` 拖入 `/Applications`。

> [!NOTE]
> GitHub 正式版使用临时签名。如果 Gatekeeper 阻止打开，请先确认应用来自官方发布，再移除应用的隔离属性。
>
> ```sh
> xattr -dr com.apple.quarantine /Applications/Markdown2.app
> ```
>
> 然后在 **系统设置 → 隐私与安全性** 中点击"仍要打开"，或直接双击打开即可。

## 从源码运行

```sh
swift run Markdown2
```

直接打开文件：

```sh
swift run Markdown2 path/to/file.md
```

构建本地 macOS app 包（仅生成 `dist`，不安装、不改变默认打开程序）：

```sh
Scripts/package_app.sh
open dist/Markdown2.app
```

默认包使用独立的 `dev.codex.md2.development` 身份，设置和恢复草稿与正式版分开。`swift run` 继续使用自己的 debug 身份。需要正式版身份时使用 `--release`；安装和设置默认程序均需明确指定：

```sh
# 安装开发版到指定位置，保留正式版
Scripts/package_app.sh --install '/Applications/Markdown2 Development.app'
# 明确替换正式安装，并设为默认 Markdown 编辑器
Scripts/package_app.sh --release --install /Applications/Markdown2.app --set-default
```

`--set-default` 必须与 `--install` 一起使用；安装目录的父目录须已存在。旧 `MARKDOWN2_INSTALL_APP` 环境变量不会触发安装。CI 仅使用 `--release` 打包，拒绝安装参数。签名仍沿用临时签名，本次不要求开发者账号或公证。

安装脚本会先验证暂存的应用，再替换目标，并在退出时清理暂存目录。替换失败且原应用无法恢复时，脚本会输出备份路径。如果发现旧的 `/Applications/.markdown2-install.*` 目录，先查看其中的 `Previous.bundle`。确认当前安装的应用可以打开且备份不再需要后，可用 Finder 的「前往文件夹」找到该隐藏目录并移到废纸篓。

运行本地验证（默认测试、独立性能检查、工作流测试及开发包校验）：

```sh
Scripts/functional_test.sh
# 另启用原生窗口/WebKit 测试，需要可用的桌面会话及相应辅助功能权限
Scripts/functional_test.sh --gui
```

GUI 跳过项会按现有清单检查，跳过不计为实际通过。脚本不再终止日常使用的应用、改写应用偏好或要求修改系统默认编辑器。

## 测试

```sh
swift test
```

用 release 构建测量行内渲染的扩展性工作负载，或与旧版本对比，见 [Docs/Benchmarks/inline](Docs/Benchmarks/inline/README.md)：

```sh
bash Scripts/benchmark_inline.sh
```

## 开发贡献

工具链要求、本地验证和 CI 检查见[贡献指南](CONTRIBUTING.md)。面向用户的变更见[变更日志](CHANGELOG.md)。

## 许可证

Markdown2 基于 [MIT License](LICENSE) 开源。内置组件和测试数据的许可及署名见[第三方清单](Docs/ThirdParty.md)。
