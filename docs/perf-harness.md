# AA 性能巡检（Perf Harness）

这套东西把“感觉卡”变成“哪个场景、哪一帧、多少毫秒、能不能复现”。它由三层组成：

```
iCTRL（手）→ AA 内的 PerfRunProbe（仪表）→ 服务器上的 aa-perf（分析）
```

- **iCTRL**：通过 Phone Bridge（`127.0.0.1:18200`）发送真实的点按、滑动、输入。
- **PerfRunProbe**：只在一次性能 run 期间运行，用 `CADisplayLink` 记录帧间隔、hitch、最差帧，并记录设备/页面/运行时状态。
- **aa-perf**：在服务器上驱动场景、从 Perf Lab 会话取回 JSONL、与上一轮对比并出报告。

这套工具不替代人对手感的判断。它负责发现退化、验证修复、给出证据；最终“跟不跟手”仍要真机确认。

## 1. 控制通道：深链

App 已注册 `agents-anywhere` scheme。性能相关命令都由这个 scheme 进入：

| URL | 作用 |
|---|---|
| `agents-anywhere://perf/config?session=sess_...` | 设置 Perf Lab 会话（上传目标） |
| `agents-anywhere://perf/open?session=sess_...` | 直接打开某个会话（夹具） |
| `agents-anywhere://perf/run/begin?run=<id>&session=<sess>` | 开始一轮，记录目标会话 |
| `agents-anywhere://perf/run/end?run=<id>` | 结束并触发上传 |
| `agents-anywhere://perf/scenario/begin?name=<name>` | 场景开始 |
| `agents-anywhere://perf/scenario/end?name=<name>` | 场景结束 |

run id 只允许 `[A-Za-z0-9._-]`；其它字符在落盘前会被替换，防止路径穿越。

## 2. 记录内容

一次 run 对应一个文件：

```
Application Support/ClientDiagnostics/Perf/perf-<runId>.jsonl
```

一行一个 JSON 事件：

| kind | 主要字段 |
|---|---|
| `perf.run.begin` | runId, session, build, appVersion, os, model, maxFPS, hitchMs, thermal, lowPower |
| `perf.scenario.begin/end` | runId, scenario, session, tab, status |
| `perf.frame` | runId, scenario, session, tab, status, fg, frames, hitches, worstMs, worstAtMs, fps, ms |
| `perf.runtime` | 目标会话的 runtime 状态变化（running/idle） |
| `perf.tab` | 当前 tab |
| `perf.keyboard` | show/hide、durationMs、curve、height |
| `perf.app.background/foreground` | 前后台切换 |
| `perf.thermal` | 热状态/低电量变化 |
| `perf.hang` | 主线程卡死 >2 s 时的符号化栈（来自现有 `MainThreadHangWatchdog`） |
| `perf.run.end` / `perf.run.abandoned` | 正常结束 / App 被杀后补写的未完成标记 |

`hitches` 的定义是单帧间隔 > 33.4 ms（两个 60 Hz 帧），与 `shell.tabs.frame`、`outline.frame` 一致，方便和旧日志对照。`worstMs` 和 `fps` 保留更细的退化信号。

记录器不写消息正文，只有 session id、行 id、帧数据、符号名和设备状态。

## 3. 上传：Perf Lab 会话

上传复用现成的认证附件接口：

```
POST /api/v2/sessions/<PerfLab>/attachments
```

- Perf Lab 是一个只收附件的会话，**不发消息、不跑任务**；上传不会生成时间线消息，agent 不会回复。
- 服务端把文件存到 Docker volume：

```
/data/docker/volumes/moonveil-cloud_moonveil-server-files/_data/<PerfLab>/file_*.bin
```

- 旁边 `.json` 记录原始文件名（`perf-<runId>.jsonl`）、大小、创建时间。
- App 上传成功后才删除本地文件；失败保留，下次前台重试。
- 设置 → Diagnostics log → Performance runs 可以查看待传文件、手动开始/停止、手动重试、分享本地文件。

## 4. 场景与夹具

`aa-perf` 默认配置在 `~/.config/aa-perf.json`。核心字段：

```json
{
  "perf_lab_session": "sess_...",
  "fixtures": {
    "medium": {"title": "Code 页 composer 官方对齐", "session": "sess_..."},
    "long": {"title": "Code 页官方 1:1 并行对齐", "session": "sess_..."},
    "stream": {"title": "Perf Stream", "session": ""}
  },
  "scenarios": {
    "scroll_long": {"fixture": "medium", "enabled": true},
    "tabs": {"fixture": "medium", "enabled": true},
    "outline": {"fixture": "medium", "enabled": true},
    "keyboard": {"fixture": "medium", "enabled": true},
    "sidebar": {"fixture": "medium", "enabled": true},
    "send_frame": {"fixture": "stream", "enabled": false},
    "streaming_scroll": {"fixture": "stream", "enabled": false}
  }
}
```

- `medium`/`long` 用现成的空闲长会话，不新建、不发消息；长度和行类型由会话本身决定。
- `stream` 需要一条短会话（配置 `session` 后才启用）；`send_frame` 和 `streaming_scroll` 会真跑一次回复，默认关闭。
- 场景开始前会做一次 warm-up，warm-up 的帧事件没有 scenario 名，不进入统计。

已实现的场景：

| 场景 | 动作 |
|---|---|
| `scroll_long` | 打开夹具，上下各 10 次 swipe（真实 velocity） |
| `tabs` | 对话 ↔ Wiki 共 10 次切换 |
| `outline` | 打开大纲，上下各 5 次 swipe，关闭 |
| `keyboard` | 点输入框弹键盘、下滑收起，重复两轮 |
| `sidebar` | 展开/关闭侧栏、侧栏列表上下滑、左缘拖拽开合 |
| `send_frame` | 输入短句并发送，测发送帧；随后中断 |
| `streaming_scroll` | 发长文提示，running 时滚动，结束时中断 |

## 5. 运行

```bash
/home/ubuntu/bin/aa-perf doctor
/home/ubuntu/bin/aa-perf run --scenario all --repeat 1 --reset-app
/home/ubuntu/bin/aa-perf analyze --notify
/home/ubuntu/bin/aa-perf list
/home/ubuntu/bin/aa-perf clean --days 30
```

- `doctor` 检查 iCTRL token、手机在线/解锁/前台、热状态/低电量、Perf Lab、附件 volume、runs 目录、`aa-session`/`aa-notify`。
- `run` 每个场景一个 run 文件、一次上传；单场景失败不影响后面的场景。
- `--reset-app` 先冷启动 AA，避免上一次残留的 sheet/tab 影响第一段测量；夜间巡检默认使用。
- `--dry-run` 只打印计划，不操作手机。
- run 结束默认自动分析并写报告。

## 6. 分析与判定

`aa-perf analyze` 会：

1. 读取最新的 batch（或 `--file` 指定的文件）。
2. 按 scenario 汇总：窗口数、时长、fps p50、hitch/s、worst p50/p95/max。
3. 排除 `fg=false`、`status=running`（非流式场景）、后台切换、低电量、严重过热窗口。
4. 在同一 `runs_dir` 中找最近一次包含相同 scenario 的 run 作为 baseline。
5. 判定：
   - `invalid`：窗口太少、时长太短、或数据被污染；
   - `regress`：worst p50 增加超过 5 ms 或 25%、hitch/s 增加超过 1、或 fps p50 下降超过 10%；
   - `improve` / `pass` / `baseline`（没有可比对象）。

报告写到 `~/aa-perf-runs/reports/`，同时打印到 stdout。`--notify` 在出现 `regress`/`invalid` 时走 Bark。

## 7. 夜间巡检

`/home/ubuntu/bin/aa-perf-nightly`：

1. `doctor` 失败 → Bark“skipped”，不跑；
2. `run --scenario all --repeat 1 --reset-app`；
3. CLI 自动分析；有回归/失败时 Bark；
4. 清理 Perf Lab 中超过 30 天的 `perf-*` 附件（不碰其它附件）。

systemd 单元在 `/home/ubuntu/bin/aa-perf-nightly.service` 和 `.timer`，默认 03:17 跑，带 5 分钟随机延迟。安装需要 root：

```bash
sudo cp /home/ubuntu/bin/aa-perf-nightly.service /etc/systemd/system/
sudo cp /home/ubuntu/bin/aa-perf-nightly.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now aa-perf-nightly.timer
```

运行日志：`/home/ubuntu/aa-perf-runs/nightly.log`。

## 8. 手机前置条件

- 解锁、AA 前台（`--reset-app` 会自己拉起）、Wi-Fi 稳定；
- 低电量模式关闭；热状态 `nominal`/`fair` 可跑，`serious`/`critical` 不建议作为基线；
- 建议充电，避免夜间掉电和低电量降频；
- 建议开引导式访问锁在 AA，避免通知/误触中断；
- 运行期间不要手动操作手机；`device_info` 与 UI 动作共用队列，脚本不用它做健康探针。

## 9. 故障排查

| 现象 | 处理 |
|---|---|
| iCTRL pairing required | 手机端 Allow；或让 App 侧重新配对 |
| `phone is locked` | 解锁后重跑；`doctor` 会先报 |
| 上传找不到 | 检查 Perf Lab session id、设置里的“Upload performance runs”、手机网络；本地文件会保留待重试 |
| `perf/open` 没反应 | 当前安装包不含本功能；先出包含 PerfRunProbe 的版本 |
| 大纲菜单找不到 | App 文案/结构变化；用 `page_source` 看实际 label，更新 `aa_perf.py` 的 `open_outline` |
| 数据全是 `invalid` | 检查 `status=running`、后台切换、低电量、热状态；确认夹具会话 idle |
| 夜间没跑 | 看 `nightly.log` 和 `systemctl status aa-perf-nightly.timer`；Bark 会发 skipped |

## 10. 已验证与边界

2026-11-28 的对照实验（同一台 iPhone、同一构建）：

- 切 tab：手动 worstMs 中位 69 ms / 15 hitches；iCTRL 61.5 ms / 16 hitches，没有污染。
- 大纲手势期间：手动 9 个窗口 0 hitch；iCTRL 7 个窗口 1 个 35 ms。
- iCTRL 段末尾的 7 hitches / 83 ms 发生时 `outline.scroll` 已经结束且 `status=running`，是后台流式造成的，不是 iCTRL。

边界：

- iCTRL 的 `settle.waited_ms` 是自动化等待，不是 App 卡顿；以端内 `perf.frame` 为准。
- 33.4 ms 的 hitch 定义偏宽松；更小的掉帧看 `worstMs`/`fps`。
- `perf.hang` 只覆盖 >2 s 的主线程冻结；更短的卡顿目前只有帧数据和既有探针。
- 长夹具只用于滚动/渲染；流式场景用短夹具，避免 agent 读长历史。
- UI 改版会让 iCTRL 的文字定位失效，需要同步更新 `aa_perf.py`。
