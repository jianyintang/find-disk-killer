# 页面切换与树展开：实施与验证

日期：2026-10-01。基线：ef25323（1.3.18）。本次实现针对页面切换、资源树、Git 工作区、目录访问程序和 Agent 聊天展开。

## 已实施

- `RootView` 使用容量为 3 的原生 hosting view LRU，保留当前页面和最近两页的 SwiftUI 状态、滚动视图。窗口只挂载一个页面；显式页面激活环境撤下离屏页工具栏、搜索和焦点动作，防止旧按钮残留；离屏页收到 `onDisappear`，返回时收到 `onAppear`。取消过期冷构建，移除原来的 50/120 ms 固定等待。冷构建在下一轮主队列提交；这不等价于保证占位已经上屏。超过缓存容量的页面会重新构建；不是所有页面永久驻留。
- 通用资源树使用扁平行级 `LazyVStack`。单分支展开替换该分支区间，多分支快速变化回退为后台全量投影。取消与版本检查阻止过期提交；行插入不执行整树几何动画。选择计数按变化的请求沿祖先链更新，刷新投影时重新计算。
- Git 工作区将目录、仓库、worktree 变成独立懒加载行。分组随资源索引在后台生成；筛选/排序和行投影在后台执行，展开复用筛选结果。组容量与数量预计算，避免每个仓库行重复汇总父组；刷新保留展开集合。聚合选择排除已清理、等待同步的项目。
- “目录访问程序”树同样按行懒加载；目录折叠状态由页面持有，事件匹配与分组移至后台，更新期间保留旧结果。
- 来源详情用单一 `StorageCompositionLayout` 适配宽窄窗口，替代包含两份资源树的 `ViewThatFits`。
- Agent 查询和当前页行投影拆分。查询缓存键包含扫描 revision、provider、扫描时间、筛选、搜索、排序、语言、隐私和模拟标题；展开、分页复用已有顺序和统计。子行缓存仅保留当前页。没有可靠 revision 的调用不会复用缓存。扫描更新取消旧投影，提交时再次检查 revision；页面返回恢复被取消的索引/投影任务。
- 监控采样的进程分类与 Bundle 标识解析移到后台，保留分类缓存、采样顺序和历史持久化。停止/重置代际阻止旧结果写回。历史聚合仍由原有 MonitorStore 管理；本次没有进行完整聚合 actor 所有权迁移。
- 新增 Instruments Points of Interest：`NavigationWarmCommit`、`NavigationColdBuild`、`ResourceTreeRows`、`WorkspaceRows`、`AgentChatQuery`、`AgentChatPageRows`。subsystem 为 `com.finddiskkiller.ui`，category 为 `Responsiveness`。区间衡量准备/提交，不代表屏幕呈现完成。

## 验证与边界

环境：Apple M5 Pro / 64 GiB，Swift 6.3.1 / Xcode 26.4.1，Release 优化。所有测试显式 `--no-parallel`，性能对照单独运行。

实际生产 `StorageResourceTreeView` 放入来源详情等价的 ScrollView、VStack 和 `StorageCompositionLayout`，100 / 1000 / 10000 叶节点、650 / 1000 pt 宽、650 pt 高，共六种情况首屏均只格式化 10 行。测试统计真实行调用，不是另写的合成行。它验证视图创建粒度；不衡量点击到屏幕呈现、滚动帧率或 GPU 开销。

Agent 生产投影函数基准：10000 根聊天、当前页 50 根，按容量排序，交替运行缓存/无缓存路径 12 轮，排除前 2 轮。最终三个独立进程的轮内中位数分别为：完整查询 4.423 / 5.226 / 5.034 ms，复用查询后的页投影 0.026 / 0.031 / 0.025 ms；三个中位数的中位数为 5.034 / 0.026 ms。该 fixture 无子代理，衡量消除全库重复查询的收益；子代理搜索、展开/折叠、分页缓存边界由独立语义测试覆盖。不能把该倍率推广为整应用提速。

已验证的行为包括：单分支与连续多分支展开相对于完整投影等价；嵌套展开保留；选择增量与完整计算等价；搜索强制展开；稳定行 ID；页缓存 LRU、过期构建取消和同一 SwiftUI State 身份；实际挂载/卸载生命周期；Agent 缓存与无缓存的结果一致性；采样停止/重置期间旧结果丢弃；异步分类后的吞吐、进程及历史增量一致性。

未宣称达成 60/120 Hz、p95/p99 点击延迟、全键盘/VoiceOver 手工验收或整机 CPU 降幅。没有 GPU-bound 证据，因此不加入 Metal、全页 drawingGroup 或全应用图形重写。完整聚合 actor 和 NSOutlineView 替换仍需使用上述标记证明剩余热点后再决定。

## 复现

```sh
swift test -c release --no-parallel
FDK_UI_PERFORMANCE_PROBE=1 swift test -c release --skip-build --no-parallel --filter chatExpansionPerformanceProbe
swift test -c release --skip-build --no-parallel --filter resourceTreeBuildsOnlyViewportRowsInProductionComposition
make lint
make project
```

Xcode 构建应使用独立 DerivedData，不启动或安装临时 App。最终验证结果及应用注册清理见下文。

## 原生窗口兼容性验证

独立 SwiftUI App 探针直接使用生产 `CachedPageHost`，按“含返回按钮/搜索的页 → 无工具栏页 → 返回原页”切换，并与直接 SwiftUI 分支挂载对照。读取实际 NSWindow.toolbar：两种模式均为有返回按钮和搜索 → 两者移除 → 两者恢复。该验证发现并修正了缓存页的工具栏残留；没有只根据视图单测推断工具栏正确。

探针在隔离的临时 DerivedData 运行原始可执行文件，不含真实扫描、清理或监控功能。原始源码、直接/缓存日志保存在本次会话的 `ui-implementation` 产物目录。菜单焦点动作探针在直接和缓存模式均未获得启用状态，因此不将它作为菜单快捷键已完整验证的证据；产品快捷键保持既有声明，手工全键盘验收仍在前述边界内。

## 最终检查

- `swift test -c release --no-parallel`：572 tests / 3 suites 全部通过，32.797 s。包含本地化完整性、清理保护及新增缓存、树、后台采样测试。
- `make lint`、`git diff --check` 通过。`make project` 只为三个新增生产文件更新 Xcode 工程引用。
- Xcode Release 无签名构建通过；产物为 arm64 + x86_64 universal binary。没有安装、发布或替换 `/Applications/FindDiskKiller.app`。
- 临时 App/辅助 App 注册已注销，三个本轮临时构建目录已删除，窗口探针进程已退出；本轮未挂载 DMG。Spotlight 与 NSWorkspace 应用解析均仅返回 `/Applications/FindDiskKiller.app`。保留正式安装版和既有发布归档。
- 原始验证日志保存在本次会话的 `ui-implementation` 目录；没有创建备份分支。
