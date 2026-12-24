# StillRead · Private Offline Reader

纯本地阅读器，支持 EPUB、PDF、TXT。没有书城、**完全不联网**、不收集任何数据、无第三方 SDK。

## 装到手机上

1. 双击 `Reader.xcodeproj` 打开 Xcode
2. 左侧点项目名 `Reader` → `Signing & Capabilities` → `Team` 选自己的开发者账号
3. 数据线接上 iPhone，顶部设备选自己的手机，按 `Cmd + R`

## 怎么往里加书

| 方式 | 做法 |
| --- | --- |
| 手机上导入 | 打开 StillRead 点右上角 ＋，从「文件」里选 EPUB / PDF / TXT |
| 邮件、浏览器、其他 App | 长按文件 → 用其他应用打开 → StillRead |
| 电脑传 | 数据线连上，访达里选 iPhone → 文件 → 把书拖到「StillRead」上 |

## 语言

界面跟手机系统语言走，覆盖 17 种：英文（默认）、简体中文、繁体中文、日语、韩语、西班牙语、法语、德语、意大利语、巴西葡萄牙语、俄语、阿拉伯语（含从右到左镜像布局）、印地语、印尼语、越南语、土耳其语、泰语。系统语言不在这个列表里就显示英文。翻译表在 `Reader/Localizable.xcstrings`，加新界面文案要记得给所有语言都补上翻译，不然那门语言会直接掉回英文原文。

App 显示名「StillRead」在所有语言下保持一致，Bundle ID 为 `com.yunxin.stillread`。右上角齿轮进入 App 设置：阅读偏好、跟随系统语言说明、内置隐私政策、用户协议、客服邮箱和版本信息。

## 视觉

主题色是暖色调琥珀棕（书本文化配色），书架、阅读工具栏、进度条统一用这个颜色；应用图标是书签样式，配套生成过。四种阅读背景（白、米黄、护眼绿、夜间）是给正文用的独立设置，不受主题色影响。

## 功能

**书架**：三列封面墙 · 书名/作者搜索 · 按最近阅读/加入时间/书名排序（记住上次选的）· 长按改书名、删除或重置进度 · 只导入一本时直接打开阅读 · 顶部「继续阅读」大卡片（最近在读那本，一点直达）· 「今天已读 X 分钟 · 连续 X 天」阅读统计

**格式**：EPUB（自己解 ZIP + 解析，不依赖任何第三方库）· PDF（PDFKit）· TXT（导入时自动转成 EPUB 结构，中文 GBK 编码自动识别，所以 TXT 也能划线/朗读/搜索；认得出「第X章」「Chapter N」这类标题就按章分，认不出才按字数切）· EPUB 章节编码统一转 UTF-8（不写 charset 或声明错编码的书不再乱码，老书打开时自动修）

**阅读**：记住读到哪（章 + 章内位置 / PDF 页码）· 目录跳转（打开就停在当前章；书没有目录时用章节自己的标题当章名）· 点屏幕中间显隐工具栏、点左右边缘翻一屏（到章首/章末再换章）· 底部章节滑块松手才跳，拖动时显示目标章名 · 读到章末浮出「下一章」按钮 · 工具栏收起时底部一行小字显示进度和时间 · 阅读中 10 分钟内有翻动就不熄屏

**排版设置**：字号 64%~256% · 行距 · 页边距 · 四种字体 · 四种背景（白、米黄、护眼绿、夜间；书自带的字色和底色统一由主题接管，夜间模式工具栏也变暗；默认「夜间模式跟随系统」，手动选了别的背景就关掉跟随）· 中文正文首行缩进两字· 设置面板半屏弹出，边调边看正文 · iPad 上正文自动限宽居中 · iPhone Duo 折叠/展开、转屏后正文按新宽度重排并保持阅读位置

**划线高亮**：选中正文文字，屏幕下方浮出「划线」按钮，点一下就标上（黄/绿/蓝/粉四色）。点已有划线能改色或删除。仅 EPUB / TXT。

**书签**：顶栏「更多」菜单里存/取消当前位置。EPUB、TXT、PDF 都支持。

**标记列表**：一个列表看完这本书所有书签和划线，点条目跳过去，左滑删除。

**书内搜索**：全书搜关键词，结果带上下文片段、显示所在章节，点一下跳过去并在正文里黄闪一下。仅 EPUB / TXT。

**剩余阅读时长**：底部一行显示「第 2/3 章 · 33% · 本章还剩 3 分钟 · 全书还剩 20 分钟」，按中日韩/拉丁文分别估算阅读速度。仅 EPUB / TXT。

**朗读**：用 iOS 系统语音念正文，暂停/继续/停止、上一段/下一段、定时关闭（15/30/60 分钟后暂停）、语速 0.5~2 倍、念完自动接下一章、页面跟着念到的段落滚，语言自动识别。锁屏、切到别的 App 继续念（Info.plist 开了 audio 后台模式），锁屏界面/耳机线控可暂停继续、切上一段/下一段；朗读中屏幕不自动锁。跨章时段落文字在 Swift 侧直接从章节文件取（`Epub.paragraphs`），不依赖后台会被挂起的 WebView。仅 EPUB / TXT。

**自动滚动**：「更多」菜单里开，底部有专用控制条（停止、减速、加速），滚到章末停 1.5 秒自动接下一章，滚动中屏幕不自动锁。仅 EPUB / TXT。

PDF 做书签 + 目录 + 进度 + 文字搜索（不做划线/朗读/时长；扫描版和带密码的 PDF 搜不了）。

## 改代码之后

- 加了新的 `.swift` 文件：项目根目录跑 `xcodegen generate` 重建工程
- 改了解析相关的（`Zip.swift`、`Epub.swift`、`TextBook.swift`）：跑 `./Tests/run-check.sh` 自检
- 改了阅读定位：已包含在 `./Tests/run-check.sh` 里（macOS WKWebView，23 项回归，要在有图形界面的登录会话里跑，机器负载很高时个别时序项会抖动）；内外屏与旋转仍需在 iPhone Duo 模拟器实际操作验收。
- 加了新界面文案：必须给 17 种语言都补上翻译，占位符（%d %@）个数要跟英文原文一致，不然那门语言下会崩

## 两个容易踩的坑（改代码时注意）

**搜索的"第几次出现"两边口径必须一致**：书内搜索是靠"关键词在本章第几次出现"来定位的——Swift 侧在 `Epub.search` 里先去掉 `<head>`，再用 `Epub.plainText(from:tagReplacement: "")`（去标签且不补空格 + 解码实体 + 折叠空白），页面里的 JS 数 DOM 文本节点（`Highlight.swift` 里的 `flatten()`）。**改了任何一边都要同步改另一边**，否则点搜索结果会跳错位置。

**TXT 的章节文件只存在缓存目录**：系统空间紧张时会清掉。`Epub.open` 里按扩展名判断，是 txt 就重新调 `TextBook.build` 重建（不能拿 zip 解码器去解纯文本）。加新格式时记得走同一套逻辑。重建必须传 `Book.textLayout`（0 = 老版本按字数切，1 = 按章节标题分）和 `Book.textTitle`（改过书名的 TXT 保留原始标题），否则章数和章内文字偏移一变，进度、书签、划线全部错位。

## 上架相关

- 隐私清单 `Reader/PrivacyInfo.xcprivacy` 已配好（2024 年起 App Store 强制要求）：声明不追踪、不收集数据，只声明了 UserDefaults / 文件时间戳 / 磁盘空间三个系统 API 的使用理由
- `ITSAppUsesNonExemptEncryption: false` 已在 Info.plist 里，每次上传不用再答出口合规问卷
- 完全不联网：项目里没有任何 URLSession / 网络请求代码，可以用 `grep -rn "URLSession" Reader/` 自查；书内自带脚本已禁用，书里引用的 http/https/ws 远程资源由内容规则拦截（`RemoteContentBlocker`）
- 调试用的启动参数（`-openBook` / `-speak`）都包在 `#if DEBUG` 里，Release 包不含

## 目录

```
Reader/
  ReaderApp.swift        入口
  Book.swift             书的数据模型 + 沙盒路径
  BookshelfView.swift    书架
  ImportService.swift    导书（拷贝、读书名作者、存封面）
  Zip.swift              ZIP 解包（EPUB 就是 ZIP）
  Epub.swift             EPUB 解析（元数据、章节、目录、封面）+ 剩余时长估算
  Highlight.swift        书签/划线数据模型 + 网页端划线用的 JS
  HighlightsView.swift   标记列表（书签 + 划线）
  SpeechService.swift    朗读（系统语音，按段落入队）
  BookSearchView.swift   书内搜索
  TextBook.swift         TXT 转 EPUB 结构
  ReadingStats.swift     阅读时长/连续天数统计
  Localizable.xcstrings  界面文案多语言对照表（17 种语言，172 条）
  Assets.xcassets        应用图标、主题色、启动背景
  PrivacyInfo.xcprivacy  隐私清单（上架必需）
  EpubReaderView.swift   EPUB 阅读器（WKWebView + 注入 CSS）
  PDFReaderView.swift    PDF 阅读器（PDFKit）
  ReaderSettings.swift   阅读设置（字号、主题等）
```

## 许可

源码可以看、学习、自己用和修改，**禁止商用**。许可证是 [PolyForm Noncommercial 1.0.0](LICENSE)。
