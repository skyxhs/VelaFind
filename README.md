# VelaFind

[![CI](https://github.com/skyxhs/VelaFind/actions/workflows/ci.yml/badge.svg)](https://github.com/skyxhs/VelaFind/actions/workflows/ci.yml) [![Release](https://img.shields.io/github/v/release/skyxhs/VelaFind)](https://github.com/skyxhs/VelaFind/releases/latest)

**VelaFind** 是一个面向 macOS 的原生即时文件搜索工具：Swift + AppKit，纯内存索引，无第三方依赖。设计理念参考 Windows 上的 Everything，但针对 macOS 的权限模型、FSEvents 与文件系统习惯重新实现，并使用原创名称与图标。

![VelaFind 界面](assets/screenshot.png)

## 安装

- **直接下载**：到 [Releases](https://github.com/skyxhs/VelaFind/releases/latest) 下载 `VelaFind-*-macOS-arm64.zip`（macOS 13+，Apple Silicon），解压后把 `VelaFind.app` 拖进「应用程序」，首次打开右键 → 打开（ad-hoc 签名、未公证）。
- **从源码构建**：`./build.sh`；运行：`open VelaFind.app`。
源码：`src/main.swift`（界面/搜索语法/文件操作）、`src/IndexEngine.swift`（内存索引、快照、并行扫描、增量更新、求值器）。

## 功能

**搜索语法**（兼容 Everything 风格语法）
- 布尔：空格 AND、`|` OR、`!` NOT、`< >` / `( )` 分组、`" "` 词组
- 通配符：`*`、`?`（默认匹配整个文件名，`nowfn:` 关闭）
- 函数：`ext:pdf;docx`、`size:>10mb`/`1kb..10mb`/`empty|tiny|small|medium|large|huge|gigantic`、`dm:today|thisweek|2026-01-01..2026-02-01`、`dc:`、`len:`、`startwith:`、`endwith:`、`parent:`/`infolder:`、`nosubfolders:`、`dupe:`、`namepartdupe:`、`sizedupe:`、`count:100`、`content:关键词`、`file:`、`folder:`
- 宏：`doc:` `pic:` `audio:` `video:` `zip:` `exe:`
- 修饰符：`case:` `nocase:` `path:` `nopath:` `ww:` `wfn:` `regex:` `noregex:`
- 正则：`regex:` 前缀，或「搜索 → 启用正则表达式」（基于 NSRegularExpression，多核并行匹配）

**搜索选项**：匹配大小写、匹配全字、匹配路径（默认只匹配文件名）、启用正则；状态栏实时显示当前生效选项，偏好在重启后保留。

**筛选器**：侧边栏 全部/文档/图片/音频/视频/压缩包/程序/代码/文件夹，可隐藏（⌘⌥S）。

**界面**
- 点击列头排序（名称/所在文件夹/大小/修改时间，升降序）
- 空搜索显示整个索引
- 双击或回车打开；空格 Quick Look 预览；右键菜单（打开 / 访达中显示 / 快速查看 / 拷贝路径·文件名·文件夹）
- 多选操作、拖拽结果到 Finder 或其他程序、选中项数量与体积统计
- 状态栏：对象总数 / 匹配数 / 耗时 / 索引状态 / 活动筛选项与选项

**文件操作**（右键菜单或「文件」菜单，支持多选）
- 重命名…：原地重命名，确认后写回索引并刷新结果——新名字不再匹配当前搜索时自动消失
- 复制副本 ⌘D：在同目录生成 “xxx 副本.扩展名”
- 复制到…：选择目标文件夹复制（同名不覆盖，自动编号）
- 移到废纸篓 ⌘⌫：删除进废纸篓（可恢复），带确认
- 拷贝完整路径 / 文件名 / 所在文件夹路径到剪贴板

**其他**
- 搜索历史前进后退（⌘[ / ⌘]）
- 书签（保存查询+筛选器+选项+排序，⌘⇧ 菜单「书签」）
- 导出搜索结果 CSV / TXT（⌘E；CSV 带 BOM，仅当前载入的结果）
- 实时更新：FSEvents 文件级监听，新增/删除/改名在 ~0.5–1 秒内增量反映到内存索引并刷新结果（超过 2000 条批量变更时自动降级为全量重建）；持久化「已应用」的事件水位 `fseventAppliedId`（只在事件真正落入内存/快照后推进），应用关闭期间发生的改动会在下次启动时回放补齐
- 索引文件夹可增删（默认 $HOME、/Applications、/Library、/opt、/usr/local）
- 帮助菜单内置语法速查

**自检 / CLI**
- `--index-cli [roots…]` 重建索引（`VELAFIND_DB` 可指定 db）
- `--search "<query>"` 输出前 12 条 + 耗时
- `--sync-cli <path…>` 模拟 FSEvents 增量同步
- `--snapshot "<query>" out.png` 无头渲染窗口截图

## 针对 macOS 的适配（与 Windows 参考实现的取舍）
- **盘符/整盘索引 → 受控的根目录集合**：macOS 有 TCC 隐私保护（桌面/文稿/下载/照片库等首次访问会弹窗，某些系统目录无权限会挂起）。默认只索引主目录 + 应用与库目录，并排除 `~/Library` 下受保护/无意义目录（Containers、Caches、Mail、Photos Library、Chrome/Edge 数据等）以及 `.app/.framework/.bundle/.photoslibrary` 等包内部。可在「文件 → 添加搜索文件夹…」自行扩展。
- **NTFS USN 日志 → FSEvents**：用 FSEvents 文件级事件驱动增量同步，替代 USN 日志实时监控。macOS 的 `~/Library` 与 `~/.xxx` 应用状态目录（浏览器/编辑器/聊天工具常驻写库）噪音极大，实时监听会忽略它们以及 `*.db-wal/*.db-shm/*.tmp` 等临时文件，避免索引器被自触发拖满 CPU；这些位置的文件仍会出现在索引中（全量重建时收录）。
- **后台服务/管理员权限 → 普通用户进程**：macOS 无需常驻服务，也没有 UAC 提权概念。
- **文件列表/快照 → 导出 CSV/TXT**：不引入 Windows 版特有的 EFU 格式。
- **不实现 ETP/HTTP 服务器**：Windows 下的远程索引共享服务协议，在 macOS 本机工具里没有对应使用场景，故不照搬。
- **Windows 外观/字体颜色选项 → 系统外观**：跟随浅色/深色模式，不提供 Windows 式自定义字体颜色设置。
- **预览、打开、定位**：用 Quick Look（空格）、默认应用打开、Finder 定位代替 Windows 资源管理器交互。

## 已知限制
- `content:` 内容搜索为未索引的线性扫描（仅 ≤16MB 的文本类文件）；在 116 万条的全量索引上无范围限制地搜索会逐文件读取，可能耗时数分钟，属于未建立内容索引时的固有限制，建议配合 `ext:`/`parent:`/`path:` 先缩小范围。
- 变音符号（diacritics）选项暂未实现（统一按小写近似）；`artist:/album:` 等媒体标签函数未实现。
- 索引条目上限单次显示 5000 条（可用 `count:` 调整，状态栏显示 5000+）。
- CSV 导出仅导出当前已载入的结果（≤5000 条）。
## 性能架构

索引层的设计核心不是「更快的数据库」，而是**纯内存、按文件名排序的紧凑索引 + 极轻量的增量更新**（`src/IndexEngine.swift`）：

- **索引结构**：全部条目放在一块连续内存里（每条固定 48 字节：大小 / mtime / ctime / 名称偏移 / 目录 ID / 扩展名偏移 / 标志），文件名与对应小写形式各存在一块连续字节池中；目录单独做去重表。1,158,203 条索引常驻内存约 130 MB。
- **有序基表 + 有序 delta + 墓碑标记**：全量重建后条目按小写文件名物理排序；单文件增删改查用二分查找定位，删除打墓碑标记，新增写入按名排序的小 delta 缓冲区；读取时把两路有序结果归并并提前截断到 `limit+1`，delta 增长到 4 万条时自动压缩合并。
- **二进制快照**：`index.db` 实为自定义二进制快照（~123 MB，含魔数/版本/分区长度校验），启动时一次读入内存（约 40 ms），替代 SQLite 的 WAL 与 B-tree 查询。
- **并行扫描**：全量重建用 `opendir/readdir + lstat` 并行遍历目录队列（最多 8 个工作线程），各线程本地缓冲，结束后合并并按小写名字排序。
- **查询编译 + 无 ARC 求值器**：查询语法解析后编译为扁平的程序节点数组（AND/OR/NOT、子串、前缀/后缀、扩展名集合、大小/时间、路径/目录、重复项、通配符、正则），评测热路径只访问原始指针与结构体，避免 Swift 引用计数在多线程下的争用；扩展名集合按长度分桶，用连续字节数组比对。
- **多核并行搜索**：超过 6 万条时把基表切成最多 8 段并行扫描，每段按名序收集至多 `limit+1` 条命中，再按块顺序合并（delta 单独扫描后归并），保证结果顺序与截断正确。
- **低延迟增量**：FSEvents 延迟 0.35 s + 0.45 s 防抖；单路径增删改在内存中微秒级完成，快照写盘延后 8 秒防抖并在退出时同步落盘。目录删除/重命名通过目录前缀扫描成批移除后代条目。
- **关闭期间变更续传**：记录已应用的事件水位 `fseventAppliedId`（退出时与快照一起落盘），下次启动以 `sinceWhen = appliedEventID` 重放关闭期间事件；根目录集合变化时重置水位并立即全量重建。快照内同时记录 `indexRootsKey`，即使重建中强退，下次启动也能识别根目录不匹配并补做重建。

### 本机实测（Apple Silicon Mac，约 116 万条，覆盖 `$HOME`、`/Applications`、`/Library`、`/opt`、`/usr/local`）

| 操作 | 旧版（SQLite） | 现版（内存索引） |
|---|---|---|
| 全量重建 | 22.8 s（索引文件 501 MB） | **4.7 s**（快照 123 MB） |
| 启动加载索引 | — | **约 40 ms** |
| 空查询（前 5000 条） | 3.9 ms | **0.6 ms** |
| `报告` | 126–137 ms | **2.1 ms** |
| `ext:pdf`（4520 条，完整全表扫描） | 40 ms | **2.5 ms** |
| `size:>100mb` | 363 ms | **0.9 ms** |
| `ext:pdf \| ext:docx` | — | **3.4 ms** |
| `size:>0 zzzzqqqq`（无命中全表扫） | — | **2.5 ms** |
| `case:startwith:Rep`（大小写敏感前缀，全表扫） | — | ~395 ms（逐条大小写敏感比对；普通忽略大小写查询走 SIMD 热路径） |
| `regex:^a.*\.txt$`（150 条） | ~400 ms | ~357 ms（正则本身开销，已并行） |
| 20 条路径增量同步（含整库快照写盘） | 4.64 s（~230 ms/条） | **约 0.36 s 总耗时（内存内每条微秒级；写盘为退出/防抖批量）** |

（`regex:` 与 `content:` 属于慢操作：默认搜索走文件名/元数据，正则需要逐条构造字符串交给 ICU 正则引擎，内容搜索需要逐文件读取。）


## 工程化测试

回归测试套件：`tests/run_tests.py`（Python 3，无第三方依赖），黑盒调用构建产物 CLI，并包含真实 App 的 FSEvents 集成测试。

```bash
cd VelaFind
python3 tests/run_tests.py            # 全量（含启动真实 App 的实时更新测试）
python3 tests/run_tests.py --no-live  # 只跑无界面/快照测试
python3 tests/run_tests.py --keep     # 保留失败现场临时目录
```

覆盖：构建与包结构、扫描与排除规则、约 100 条搜索语法断言（布尔/通配符/路径/大小/日期/重复项/内容/正则/修饰符组合）、快照损坏模糊测试、增量同步（增删改/改名/目录树/类型互换/特殊字符）、2 万文件规模性能与并发读、无头窗口截图、真实 App 的 FSEvents 新增/改名/删除与退出/水位持久化。测试报告见 `TEST_REPORT.md`。

## 图标

应用图标源文件位于 `assets/VelaFind-icon-1024.png`，构建时使用 `AppIcon.icns`。

## 许可证

MIT License，详见 `LICENSE`。

## 致谢与非官方声明

VelaFind 的搜索语法与交互理念参考了 voidtools 的 Everything，但本项目是独立实现，与 voidtools 无任何关联；VelaFind 的名称、图标和代码均为本项目原创。
