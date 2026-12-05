<p align="right">
  <a href="README.md"><kbd>English</kbd></a>
  ·
  <kbd>简体中文</kbd>
</p>

# DSH 截图翻译

一个独立的 DeepSeekRuntime 截图翻译插件，可识别 Windows 屏幕任意区域中的文字。插件使用 DSH 已配置的识图模型，保留可选择的原文，并在同一个结果窗口中展示译文、本地词典释义和自然语言意思拆解。

![单词释义结果](docs/word-lookup.png)

## 功能

- 使用可自定义的全局快捷键截取屏幕。
- 单窗口顶部固定显示可选择的原文，下方使用“译文”“单词释义”“意思拆解”三个页签。
- 通过 DSH 模型目录完成识图与翻译，插件不保存独立 API Key。设置页可分别选择只负责 OCR 的识图模型和负责翻译、语境释义与讲解的分析模型。
- 按语种查询 Yomitan 及 Yomitan 格式的本地词典。
- 单词释义采用接近 Yomitan 的信息层级，突出词头与读音，区分词性、词典来源、编号义项、释义、例句和翻译来源，并为日文字符使用合适的系统字体。词典来源使用独立圆角胶囊标签，文字水平和垂直居中，紧跟在左侧词性标签后显示；日文例句与中文译文按原词库结构分成上下两行。
- 内置 ECDICT 英汉词典，首次使用时自动导入 SQLite。
- 支持日语辞书形查询，并在缺少语言信息时根据文字特征自动判断。
- 日文原文优先命中完整活用形，例如 `使わず → 使う`；悬停不会把整段连续文字当成一个词，双击会校正到词典词段。
- 首次截图只生成译文和意思拆解，不提前运行整段单词分析。悬停或划选单词后，本地词典和模型语境释义会同时查询，词典内容先显示，语境释义区域用跳动的省略号表示加载状态。
- 模型返回后，语境释义在标签下方原位替换加载提示；模型查询失败时，已经显示的词典内容会保留。
- 意思拆解按可理解输入思路组织：非英语原文先用一句更短、更简单的原文语言复述，再用两到三句日常中文说明当前意思、语气、语境和一个最有用的表达。模型 JSON 被截断或格式略有错误时，只提取解释正文，不把字段名或代码外壳显示给用户。
- 结果页提供“朗读”按钮，使用 Windows 已安装的对应语言离线语音，优先朗读词典读音。
- 最近翻译移入右侧抽屉，设置页只保留紧凑入口，列表与完整结果在抽屉内滚动查看。
- 设置页切换模型后立即保存，下一次截图直接使用新模型。
- 结果窗口底部提供 OCR 与分析两个模型选择按钮。切换 OCR 模型会立即重新识别当前截图，切换分析模型会立即用现有原文重新生成译文和意思拆解。
- 悬停查词与划词查词可独立开启，也可同时使用。
- 结果字号支持 80%–160%；设置齿轮与最小化、最大化/还原、关闭按钮同尺寸并排位于右上角。最小化后会在刚刚点击的最小化按钮位置显示圆形的谷歌翻译图标悬浮窗，左上角或右上角也保持圆心对齐，可自由拖动。拖动图标后单击展开时，完整窗口保持最小化前的尺寸，并重新定位到它自己的“最小化”按钮圆心与图标圆心重合。为保证圆心严格重合，图标靠近屏幕左侧时窗口可能有一部分超出可见桌面。右键可还原或关闭。最大化状态下拖动标题栏会先还原窗口再继续移动。
- 结果窗口会记住最后一次手动拖动边缘设置的大小，并在之后每次截图时继续使用；尺寸按 DPI 独立单位保存，超过当前虚拟屏幕时才会缩小到可用范围。
- 原文区、设置浮层、页签、来源标签和主要按钮采用圆角设计。
- 结果窗口可缩放，长内容支持隐藏滚动条下的鼠标滚轮和键盘阅读。
- 可追加个人提示词规则，同时保留固定 JSON 结构和截图防注入规则。
- 最近翻译只保存文字，不保留截图。

## 系统要求

- Windows 上的 DSH Desktop。
- Windows PowerShell 5.1，Windows 已自带。
- DSH 中已配置支持图像输入的模型。
- Node.js 24 或更高版本，用于词典索引和 Host 插件。

## 安装

本项目是标准 DSH bundle，可通过“设置 → 插件 → 添加插件”安装，也可使用 DSH 插件管理器安装整个包目录。不要只复制 `lib/client.js`，还必须同时安装 bundle patch。

安装后打开“设置 → 截图翻译”选择快捷键和识图模型。默认快捷键为 `Alt+Z`。

## 本地词典

仓库内置 ECDICT，文件位于 `data/dictionaries/ecdict.csv`。插件首次启动时会创建本地 SQLite 索引并自动启用 ECDICT。MIT 许可证位于 [LICENSES/ECDICT-MIT.txt](LICENSES/ECDICT-MIT.txt)。

设置页还支持导入 Yomitan ZIP、ECDICT CSV 和 ECDICT SQLite。导入的原始文件和统一索引都会保存在本插件的 `data/dictionaries` 目录，备份插件目录即可一并备份词典。

开发过程中使用的专有《小学館3日中》词典没有随项目分发。用户只有在获得出版方许可后，才应自行导入该词典。

## 数据与隐私

运行设置和最近文字结果保存在：

```text
%USERPROFILE%\.dsh\screenshot-translator
```

所选截图会暂时保存在该目录，并在分析结束后删除。图片只会通过 DSH 配置的附件服务和 LLM 服务发送给本插件中选择的模型。词典查询完全在本机完成。

## 开发与测试

```powershell
node --test test/screenshot-translator/host.test.mjs test/screenshot-translator/dictionary.test.mjs
node test/client-verify.mjs
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\test\screenshot-capture\lookup.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\test\screenshot-capture\smoke.ps1 -ExerciseUi
```

原生 UI 测试会使用真实的 WinForms 结果窗口，并覆盖 130% 与 160% 字号、长内容滚动、最小窗口、图标对齐和助手重启。

## 插件市场

直接公开 GitHub 仓库不会自动进入默认 DSH 插件市场。社区市场从 `awesome-dsh-plugin` 读取经过收录的项目，因此还需要向该仓库提交 PR。

本项目也提供格式 1 的自定义 Discover 索引：

```text
https://raw.githubusercontent.com/Rem114/dsh-screenshot-translator/main/market-index.json
```

在“插件 → 发现 → 索引来源”中添加该地址后，就能从本仓库浏览并安装插件。

## 许可证

插件源码采用 [MIT License](LICENSE)。第三方材料与未包含内容记录在 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
