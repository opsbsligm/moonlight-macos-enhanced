# AI Native 五维定位：已落地能力与路线图

> 本文回答一个问题：这个客户端「AI Native」到底指什么。按全局规则的五维基准
> （①Agent-first OS、②数据写入即语义化、③事件驱动 Agent Swarm、④知识自动回流、
> ⑤自然语言操作面）逐条对照，写明哪些维度已经有代码在跑、哪些还只是方向。
> 判断标准与门禁规则一致：**规则文字、计划和静态核验不冒称已部署平台能力**。

## 已落地：② 数据写入即语义化

每次用户与串流的交互在写入日志的同时就被赋予机器可读的语义，而不是事后再去猜。
入口是 `AIEventEmitter`（`Limelight/macOS/Helpers/` 下的单例，串行队列落盘，
事件先在内存里排好序再原子追加），
事件统一写到 `~/Library/Logs/Moonlight/ai-events.jsonl`（路径可用
`ML_AI_EVENTS_PATH` 覆盖，测试就靠这个变量把产物钉到临时目录），
一行一个 JSON 对象，字段固定：`seq`（本会话单调序号）、`ts`（ISO 时间）、
`event`（事件名）、以及事件自带的键值。

当前埋了八类事件，覆盖串流生命周期与关键交互：

| 事件 | 写入时机 | 关键字段 |
| --- | --- | --- |
| `key_mapping` | 键盘映射模式确定时 | `mode`（typed/legacy） |
| `edge_controls_opened` / `edge_controls_closed` | 侧边控制栏开合 | `edge`（0 左 / 2 右） |
| `mouse_capture` | 鼠标捕获进入/释放 | `captured`、`fullscreen` |
| `stream_started` / `stream_stopped` | 串流开始/结束 | `stop_reason`、`stop_ms` |
| `ai_cli` | 每次 `--ai-native` CLI 调用 | `mode`、`exit` |
| `diagnostics_report` | 拷贝诊断报告 | — |

门禁是 `scripts/ai-native-event-stream-tests.py`：22 项静态检查（埋点齐全、
字段形状、落盘路径、Release 生效条件）加 8 个变异红证（删一个埋点、改一个字段
名，门禁必须红）。这些检查只证明代码形状对，不替代真机复现。

## 已落地：⑤ 自然语言操作面（底层入口）

`--ai-native` CLI 挂在 `applicationWillFinishLaunching`，Release 构建生效，
无该参数时零副作用（不抢焦点、不建文件）。两个子命令：

- `--ai-native report`：打一份当前会话的语义化状态摘要（版本、git 提交、
  事件计数），供上层 Agent 一次性取走；
- `--ai-native events`：把 `ai-events.jsonl` 原样打到 stdout，供上层做
  事件流消费。

退出码固定 0/1/2，便于脚本判定。这一步给的是**操作入口**：外部 Agent 可以
不碰 UI 就知道串流在什么状态、刚刚发生了什么。真机验证过
（`report` 输出的 `git_commit` 与安装包精确匹配，`events` 输出与文件逐行一致）。

## 路线图：① Agent-first OS

现状是「人用鼠标键盘，Agent 从旁边看日志」。目标是反过来：Agent 可以像人一样
操作串流——开始/停止会话、切主机、调设置、触发侧边栏——而不需要模拟点击。
前置条件是把 ⑤ 的入口从「只读」扩到「可写」：给 CLI 加动词（`start`、
`stop`、`edge`、`setting`），每个动词内部复用与 UI 完全相同的代码路径，
保证「Agent 点的按钮和人点的是同一个」。

## 路线图：③ 事件驱动 Agent Swarm

`ai-events.jsonl` 现在是「写完放着」。目标是订阅：事件落盘即唤醒对应 Agent
（例：`stream_stopped` 且 `stop_reason` 异常 → 诊断 Agent 自动读
diagnostics-report 并给出结论；`edge_controls_opened` 高频抖动 → 输入
映射 Agent 复核键位）。落地形式是仓库外的消费者进程，客户端侧只需保证
事件流稳定、字段不漂移（门禁已经在管）。

## 路线图：④ 知识自动回流

Agent 从串流现场得出的结论（主机 NvEnc 配置、某键位在某布局下的行为）
目前靠人手动记进知识管道。目标是按 WeKnora 场景归属自动落账：
每次 `diagnostics_report` 或异常 `stream_stopped` 生成一条带证据引用的
候选知识，人只裁决不抄写。

## 一句话

这一轮把**数据**（②）和**入口**（⑤）做成了可被门禁保护的实现；
①③④ 是它们的自然延伸，方向已按五维写死，但还没有代码——
谁引用哪个维度时，以本文的「已落地 / 路线图」划分为准。

## 边界声明

- 五维是**基准**，不是完成度记分。本文「已落地」两项都过了门禁与真机抽验，
  但 ⑤ 的可写动词、③ 的订阅消费者还没有代码，引用时不要把「入口存在」
  读成「Agent 已经在操作」。
- 事件文件是用户日志目录里的产物：脱敏规则见
  [`diagnostics-report.md`](diagnostics-report.md)，事件本身不含主机凭据，
  但 `stream_started` 之后的会话元数据算「用户内容」，外发前按该文档处理。
- 本文引用的代码路径以合并当日为准；门禁脚本改名或移动时，由对应门禁的
  检查项自己报错，不靠本文记住。
