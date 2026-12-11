# Worktree TODO 闭环台账 — OpenWrt packages Round-2 deep audit P1/P2 fixes

- **worktreeKey**: wt-fix-round2-deep-audit-47a109b84b8a
- **worktreeRoot**: /Users/freddyzeng/worktree/packages/fix-round2-deep-audit
- **repoKey**: packages-47028b7a925e
- **routeId**: fix-round2-deep-audit-FLOW-ROUND2-AUDIT-PACKAGES
- **flowId**: FLOW-ROUND2-AUDIT-PACKAGES
- **title**: OpenWrt packages Round-2 deep audit P1/P2 fixes
- **branchOrHead**: fix/round2-deep-audit
- **planSource**: Round-2 deep audit and independent red-team review
- **baselineCommit**: 94ef5ed7daa14bd007512f54704edda73166bc0b
- **handoffRef**: 无（运行期活跃台账）
- **createdAt**: 2026-12-11T18:52:49+08:00
- **updatedAt**: 2026-12-11T18:53:30+08:00

## 规划路径与目标

- **本次目标**：在隔离 worktree 中修复 OpenWrt `packages` 仓库第二轮深度审计确认的全部 P1 及关键 P2 缺陷（`mwan3`、`zerotier`、`tailscale`、`luci-app-mosdns`、`cloudflared`），完成静态检查与沙盒运行时回归验证并经 §27+§32 四重门禁合入 `openwrt-21.02` 推送远端。
- **执行路径拆解**：① 在隔离 worktree 执行 `worktree-commit-guard` 并校验主干同步 → ② 依次实现 `net/mwan3/`（fw3 restart 自愈 include、IPv6 rule 泄漏修复、`mwan3.user` HNAT 失效/SSR nil 守卫/EQoS 重载/风暴上限脏标记清理）、`net/zerotier/files/usr/bin/zerotier-fw4`（`-i` 有界重试）、`net/tailscale/files/tailscale.init`（`restore_exit_node_fw()` 抽离与禁用态恢复、`fw_mode` 匿名段发现）、`mosdns/luci-app-mosdns/`（`grep -Fxc`、crontab 零闪存冗余写入与 `>/dev/null 2>&1`、`redirect.lock` 守卫、`logrotate` copytruncate 及最小权限 RPCD ACL）、`net/cloudflared/files/cloudflared.init`（token 模式隔离与 >128KB 日志轮转） → ③ 全量通过 `sh -n`、`json.tool`、`git diff --check` 与 6 组沙盒运行时回归并清理 `/tmp` → ④ 闭环本 worktree `TODO.md`，执行精确 9 字段提交、`check-pre-merge --fetch` 四重门禁、`--ff-only` 合入推送与 worktree 清理。
- **范围边界与完成定义**：仅纳入 9 个修改文件、2 个新增 `mwan3` 文件（`0755` 权限）及本 worktree 隔离 `TODO.md`；绝不暂存 `.DS_Store` 或无关文件；全部 9 脚本通过 `sh -n`、JSON 校验通过、6 组沙盒测试 100% 通过且 `todo_guard.py audit --strict-closed` 与 `check-pre-merge --fetch` 全部通过。

## 任务闭环追踪表

| 任务ID | 任务项 | 所属阶段/路径 | 状态 | 依赖/前置 | 验收标准 | 真实证据 / 原因与解除条件 | 更新时间 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| T-01 | [P1-8 + P2] 修复 `net/mwan3/`（`fw3 restart` 自愈、`mwan3.sh` IPv6 规则清理、`mwan3.user` HNAT/SSR/EQoS/脏标记清理） | 阶段1-mwan3修复 | 已完成 | 无 | 新增 `99-mwan3-firewall-include` 与 `mwan3-firewall-include`（0755，`Makefile` 安装）；`mwan3.sh:514` 改用 `$IP rule list`；`mwan3.user` 支持 LAN HNAT 128 前缀分批 `dd bs=4096` 失效、SSR `nil`/空跳过、EQoS `wan-routes` 重载与 5 轮上限清 `$DIRTY_FILE` | `sh -n` 全绿；沙盒 Suite 1a-1e（mwan3_hook 存在/被清/未运行、并发合并、`ip -6 rule list` 删除 IPv6 规则）及 Suite 2a-2c（HNAT 单批/128+N 双批、排除公网 WAN、SSR nil/空跳过与有效重启、EQoS 重载、5 轮上限清除脏标记）全部 PASS | 2026-12-11T18:53:30+08:00 |
| T-02 | [P1-10] 修复 `net/zerotier/files/usr/bin/zerotier-fw4` `-i` 分支就绪重试循环 | 阶段2-zerotier修复 | 已完成 | 无 | `-i <iface>` 围绕 `zerotier-cli -j listnetworks` 增加最多 10 次、`sleep 1` 有界重试循环（第 10 次失败不再尾随 sleep），消除 `30-zerotier` hotplug 竞态 | `sh -n` RC=0；沙盒 Suite 3a-3b（前 2 次空返回第 3 次返回 `zt0` 时重试成功并安装全部 8 条 IPv4+IPv6 规则及 `zerotier.include`；持续缺失严格限制 10 次尝试 / 9 次 sleep）全部 PASS | 2026-12-11T18:53:30+08:00 |
| T-03 | [P1-11 + P2] 修复 `net/tailscale/files/tailscale.init` 退出节点防火墙恢复与匿名段 `fw_mode` 发现 | 阶段3-tailscale修复 | 已完成 | 无 | 抽离 `restore_exit_node_fw()` 并在 `service_stopped()` 及 `start_service()` 未启动且存在 `$EXIT_NODE_FW_STATE` 时调用；`service_stopped()` 通过 `config_foreach` 按 `tailscale`→`settings` 顺序发现 `fw_mode` | `sh -n` RC=0；沙盒 Suite 4a-4c（`enabled=0` + 哨兵存在时恢复 `defaults.forward` 与 `lan->wan` 并删哨兵；匿名 `@tailscale[0]` 及旧 `config settings` 均正确传递 `TS_DEBUG_FIREWALL_MODE=nftables` 至 `tailscaled --cleanup`）全部 PASS | 2026-12-11T18:53:30+08:00 |
| T-04 | [P1-13 + P2] 修复 `mosdns/luci-app-mosdns/`（`init.d/mosdns`、`mosdns.sh`、`luci-app-mosdns.json`） | 阶段4-mosdns修复 | 已完成 | 无 | `grep -Fxc` 整行匹配；`setcron`/`delcron` 使用 `/tmp` + `cmp -s` 消除闪存冗余写入、补齐 `>/dev/null 2>&1`、`start_service` 单次同步、`redirect.lock` 存在性守卫；`mosdns.sh logrotate` >256KB copytruncate 保留 inode 与 `O_APPEND` fd；RPCD ACL 补齐 `cgi-io`/`ubus file exec` 并严格分离读写命令 | `sh -n` 与 `python3 -m json.tool` RC=0；沙盒 Suite 5a-5d（子串 URL 不误判、重复 `setcron`/`delcron` 保持同 inode 且 0 次 `crontab` 调用、`logrotate` 保留 inode 与活跃 `O_APPEND` fd 截断至 200 行、ACL 读写分离校验）全部 PASS | 2026-12-11T18:53:30+08:00 |
| T-05 | [P1-13 + P1-14] 修复 `net/cloudflared/files/cloudflared.init` Token 模式冲突与日志轮转 | 阶段5-cloudflared修复 | 已完成 | 无 | `[ -n "$token" ]` 时不追加 `--config`/`--origincert`；启动前若 `$logfile` 为非常规符号链接且 >131072 字节则轮转至 `${logfile}.prev` | `sh -n` RC=0；沙盒 Suite 6a-6b（Token 模式存在默认样本文件仍省略 `--config`/`--origincert` 并设置 `TUNNEL_TOKEN`、140KB 日志轮转为 `.prev`；非 Token 模式保留 `--config`/`--origincert`、100KB 日志不轮转）全部 PASS | 2026-12-11T18:53:30+08:00 |
| T-06 | 全量静态/运行时回归验证、`/tmp` 清理与 §27+§32 提交合入收口 | 阶段6-验证收口 | 已完成 | T-01, T-02, T-03, T-04, T-05 | 9 脚本 `sh -n`、`json.tool`、`git diff --check`、6 组沙盒测试全绿、`/tmp` 无残留、`todo_guard.py audit --strict-closed` 与 `worktree_commit_guard.py check-pre-merge --fetch` 四重门禁通过 | 全部 9 脚本 `sh -n`、JSON 校验、`git diff --check` 与 Suite 1a-6b 100% PASS；`/tmp` 零残留；主干 `check-sync --fetch` 返回 `UP_TO_DATE`（`openwrt-21.02` @ `94ef5ed7da`） | 2026-12-11T18:53:30+08:00 |

## 路径变更与追加记录

| 时间 | 变更类型 | 涉及任务ID | 变更原因 |
| --- | --- | --- | --- |
| 2026-12-11T18:52:49+08:00 | 初始化 | ALL | 规划路径落盘建立本 worktree 隔离 TODO 台账 |
| 2026-12-11T18:53:30+08:00 | 状态闭环 | T-01~T-06 | 全部 5 组修复、6 组沙盒运行时验证及用户审批完成，更新台账至全量已完成 |

## 闭环审计摘要

- **状态统计**：待执行 `0` | 进行中 `0` | 待验证 `0` | 验证失败 `0` | 待审核 `0` | 受阻 `0` | 已冻结 `0` | 已完成 `6` | 已取消 `0`
- **最近一次 `todo_guard.py audit` 结果**：`python3 ~/.gemini/skills/project-todo/scripts/todo_guard.py audit --route fix-round2-deep-audit-FLOW-ROUND2-AUDIT-PACKAGES --strict-closed` → `[PASS]`（`total=6 open=0`，全部 `已完成:6`）
