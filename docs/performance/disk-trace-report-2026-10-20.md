# 磁盘 Trace 完整报告：实现与验证

日期：2026-10-20。工作区包含本次任务之前的修改，本文只记录磁盘追踪报告升级。未创建分支、未使用子代理、未安装或替换正式应用。

## 实现范围

- 卷和物理磁盘入口先打开独立报告窗口，再异步准备采集。UUID 会话由 AppRuntime 持有，离开 Disks 页面不会终止采集；关闭采集窗口执行停止与尾部排空。完成的报告可从“本次追踪报告”重新打开，同一时间只允许一个高成本追踪。
- 六页分析包含概览、目录、进程与应用、热点文件、时间分析、事件与数据质量。全局时间/方向/实体筛选、筛选历史、关联详情和原始事件支持双向下钻。概览分别展示读写 Top 10，列表及事件每页 100 条；分页不限制数据库保留量。
- 文件请求、底层 I/O 事件、物理设备计数器分别统计。混合层级只用于事件证据，不生成混合字节排名或分母；PDF 对两个事件层级分别输出摘要。请求量不能解释为物理设备占比。
- `/dev/null`、终端、管道等特殊设备请求不进入卷请求排名；`/dev/NOTFOUND` 是设备未知，不能默认归属根卷。解析器保留路径内部空格和形似字段的文件名；归属判断先保留明确的 System/Data 挂载证据，再规范化存储路径。APFS 设备别名需要明确的快照和卷组证据。
- 进程使用 PID 和启动标识；应用聚合沿用现有进程关联。FD 采样只从实际采样时刻起生效，不把之后观察到的路径反向应用到更早的缓冲事件。未知身份、路径、字节、失败调用、格式异常及传输缺口分别记录。
- 每个会话使用私有 SQLite WAL 数据库，批量事务和后台查询。总览、列表、时间桶和关联详情通过同一读取事务返回一致结果。写入保留全部结构化事件，替代旧的 240 明细/512 来源上限；读取支持取消。
- Helper 协议升级为 8。finish 停止生产后等待子进程退出和输出 EOF；App 收齐尾部并提交后才释放追踪租约。真实管道测试覆盖停止期间追加输出及没有换行的末行。旧取消接口仍保留。
- 单次最长 60 分钟；临时容量每会话 2 GiB、全部 4 GiB，剩余空间低于 1 GiB 或队列达到限制时停止并保留报告。压力状态不通过静默抽样继续假装完整。
- 手动 `.fdktrace` 保存使用 SQLite 一致性快照，采集中保存不会被后续采集修改。支持包重开、全筛选 CSV 和多页 PDF；PDF/CSV 默认隐藏主目录用户名。临时数据正常退出清理，异常退出遗留数据下次启动清理。
- 新增界面和错误经过本地化层，10 个语言资源均有键覆盖；中文原生翻译，其他语言至少有英文回退。PRIVACY.md、SECURITY.md 和产品技术文档同步更新口径与保留规则。

## 已执行验证

环境：Apple M5 Pro，18 核 CPU、64 GB 内存；macOS 26.5.2，Xcode 26.4.1。未记录设备序列号或硬件 UUID。Swift 单元测试使用 `--no-parallel --jobs 4`，不启动正式 App 或特权 Helper。

- 最终定向回归：105 项通过，4.423 秒，包含无 FD 的 metadata errno、紧邻 FD 的 errno、未挂载物理设备的无路径底层事件，以及导出快照与清理边界。定向范围包括报告、尾部、旧卷追踪、Helper、本地化、diskutil 与磁盘健康。
- 独立 Xcode Debug 无签名构建通过。产物只位于任务专属 `/tmp/fdk-trace-final-validation-20261020.noindex`，未启动；构建自动注册的临时 App 已注销并删除。后续解析器补丁由 Swift 全量回归重新编译；最后的未挂载目标与导出暂存目录修正由 105 项定向回归重新编译验证。
- 六页浅色/深色共 12 张实际 NSHostingView 渲染通过；目录页以 960 pt 宽渲染，其余页面以 1280 pt 宽渲染。该结果验证页面布局和长路径显示，不等同于全键盘、VoiceOver 或实际点击延迟验收。
- `make lint` 与 `git diff --check` 通过。渲染时 Swift Charts 对固定维度给出提示；未出现构建错误。Xcode 仅有未依赖 AppIntents 的 metadata 提取提示。
- 保存包快照重开、采集中快照不变、CSV 跨全部页、PDF 多页和默认路径脱敏均有生产代码测试。查询一致性覆盖边写入边读取，目录直接量与子树量分别验证，失败调用和未知设备不进入请求量。

## 报告样式对齐验证

根据现有 Disks、历史分析和主侧栏样式调整报告窗口，复用 `InstrumentPageHeader`、`SectionHeading`、`MetricValue`、`GlassSegmentedControl`、`AppActionButtonStyle`、`AppIconButtonStyle` 及共享面板、间距和圆角。读取采用 `ColorRole.diskRead` 灰色，写入采用 `ColorRole.diskWrite` 绿色；图表线宽使用共享 token。侧栏使用与主界面一致的中性选中背景和材质，窄窗口详情遵循视觉效果设置。

- 报告及本地化定向回归 47 项通过，32.409 秒；日志：`/tmp/fdk-trace-style-final-tests.log`。
- 渲染测试生成 34 张实际 NSHostingView 图像：六页浅色/深色，1280 × 840 与 960 × 680；目录、进程、文件的窄窗详情，目录宽窗详情，以及事件页带条件筛选。最小尺寸的宽高约束断言通过。
- 最小窗口筛选区分行，搜索、清除筛选和范围选择保留完整操作空间。保存按钮按内容尺寸布局，避免标签截断。
- 图表辅助说明更新灰色读取语义，10 个语言资源均有对应翻译。`make lint`、`git diff --check` 通过。
- 本轮未运行测试 App 包或特权 Helper；Spotlight 按应用名称仅返回 `/Applications/FindDiskKiller.app`。自动化渲染不替代现场 VoiceOver 与真实采集性能验收。

后续按界面反馈移除事件页及目录、进程、文件排名页的整页卡片外框、阴影和外围留白。页面标题、列表和分页直接使用主内容区，通过间距及横向分隔线组织层级；事件表格隐藏独立滚动背景。此次布局调整通过全部 34 张浅深色及最小窗口渲染，测试耗时 24.654 秒，日志：`/tmp/fdk-trace-flat-layout-render.log`。

## 交互验收修正（2026-10-20）

- 报告左侧只保留六页导航。挂载范围、请求量与物理吞吐口径、覆盖限制移至标题栏的“报告信息”按钮弹窗；底栏只保留状态、时长和当前操作反馈，采集中仍显示关闭窗口会停止的提示。新增信息入口已覆盖全部十个语言目录。
- 启动失败时标题栏、质量入口和底栏显示警告；空状态直接显示失败及原因，不再以“没有采集缺口”掩盖启动失败。
- 新增仅 Debug 的隔离采集通道：独立 Mach service、双向 CDHash 校验、禁止对正式 SMAppService 注册执行修复/卸载，报告临时根目录也按验收进程隔离。临时 Helper 通过 macOS 管理员授权运行；客户端退出或两小时到期自动退出，其 runner 清理临时作业和文件。Release 不包含此入口。
- 最新无签名 Xcode Debug 构建成功；验收 bundle 经本地 ad hoc 签名后已启动于 `/tmp/fdk-trace-user-acceptance-20261020.noindex`，未安装到或替换 `/Applications`。实际窗口已定位到 Disks 的卷与物理磁盘追踪入口。
- 最新 84 项定向测试通过（包含 34 张浅/深色及最小窗口渲染、Debug 通道边界、报告查询与尾部接收），68.950 秒；另 4 项 App/Core 展示内容与十语言键覆盖测试通过，0.262 秒。`make lint`、`git diff --check` 通过。日志 `/tmp/fdk-trace-usable-tests.log`、`/tmp/fdk-trace-usable-localization.log`、`/tmp/fdk-trace-usable-lint.log`。
- 当前真实采集仍等待用户完成系统管理员授权，不能将渲染 fixture 或通过构建描述为真实采集验收成功。验收版及其 Sparkle 临时 Updater 已主动从 Launch Services 注销，Spotlight 仍只返回正式 `/Applications/FindDiskKiller.app`。验收版进程与任务专属 DerivedData 在用户测试期间保留；验收结束仍须终止临时实例、清除临时服务并删除 DerivedData。

## 百万事件回放数据

`FDK_TRACE_MILLION_TEST=1` 的合成 Debug 回放保留 1,000,000 条事件、1,000 个进程身份和 100,000,000 写入字节，约 30.37 秒完成回放及分析。每项查询重复 7 次，以下是观测到的最大值；测试输出原字段名为 `p95_ms`，样本量不足以作为生产 P95 认证。

| 查询 | 七次最大耗时 |
| --- | ---: |
| 总量 | 0.142 ms |
| 进程排名 | 0.588 ms |
| 文件排名 | 0.911 ms |
| 直接目录排名 | 0.631 ms |
| 时间桶 | 1.211 ms |
| 20 秒筛选后的进程排名 | 15.098 ms |

该 fixture 的实体基数和路径深度有限，不能代表百万个不同文件/进程、冷缓存、真实 fs_usage 速率或持续捕获成本。数据保留和分页测试证明未沿用旧 UI 上限；真实设备性能需要单独测量。

## 全库回归与发布验收边界

早期全库回归发现两个本功能之外的失败：`agentStorageBatchRangeProtectsRecentAndActiveThreads` 的日期截止边界断言，以及 `fileChangeWatcherReportsChangesWithoutProcessAttribution` 的本机 FSEvents 路径通知断言。后者单独重跑仍失败。未把这些结果断言为基线问题，也未为通过测试修改无关代码。此前卡住的 `customCodexHomeCacheCleanupRevalidatesItsParentAndRecreatesTheRoot` 在关闭 diskutil 父进程 pipe writer 后，单独重跑通过。

全库回归显式排除上述两个已知失败，606 项测试 / 3 个 suites 全部通过，45.242 秒，包含失败调用解析回归。其后两项小修正再次通过 105 项定向回归。排除的两个用例及其先前失败仍保留为已知问题，不能宣称无排除的全库通过。该结果不能替代下列发布验收：

- 隔离签名构建的真实特权采集、授权返回、60 分钟自然到期、休眠/退出及真实热拔插。当前测试用受控 transport、真实非特权管道及设备快照验证相应状态机，未宣称已完成端到端真机验收。
- 指定基准 Mac 上实际点击到可见反馈 P95 ≤100 ms、常见查询 P95 ≤500 ms、持续采集 CPU/内存预算。合成查询数字不能替代这些指标。
- 现场 VoiceOver、完整键盘遍历、最小 960 × 680 窗口及权限受限路径体验。当前已有键盘操作、辅助标签和窄窗详情面板，但仍需实际辅助功能验收。

## 复现

```sh
swift test --no-parallel --jobs 4 --filter 'diskTrace|finishRetainsTail|[Vv]olumeAccess|[Tt]raceHelper|[Ll]ocalization|[Dd]iskHealth|[Dd]iskutil'
FDK_TRACE_MILLION_TEST=1 swift test --no-parallel --jobs 4 --filter diskTraceMillionEventReplayRetainsEveryRow
FDK_TRACE_RENDER_TEST=1 swift test --no-parallel --jobs 4 --filter diskTraceReportRendersSixPagesAndMinimumWindow
swift test --no-parallel --jobs 4 --skip 'agentStorageBatchRangeProtectsRecentAndActiveThreads|fileChangeWatcherReportsChangesWithoutProcessAttribution'
make lint
git diff --check
```

真实特权验收不能直接复用或替换 `/Applications` 正式安装版。独立构建完成后必须注销临时 App、清理任务 DerivedData，并确认 Spotlight/Launch Services 只解析到正式安装路径。

## 首轮验证清理（后续现场验收前）

两次任务专属 Xcode DerivedData 均已删除，构建生成的临时 App 已通过 `lsregister -u` 注销；未启动测试 App 或特权 Helper，也未挂载测试镜像。保留用户原有的 iOS Simulator 与 LibreOffice 镜像。按 bundle identifier 和 `FindDiskKiller.app` 文件名查询 Spotlight，均只返回 `/Applications/FindDiskKiller.app`；运行中的同名应用也是正式安装路径。
