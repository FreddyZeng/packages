# Worktree TODO 闭环台账 — OpenWrt packages P1/P2 audit fixes

- **worktreeKey**: wt-fix-three-repo-audit-p1p2-228590ccdd8c
- **worktreeRoot**: /Users/freddyzeng/worktree/packages/fix-three-repo-audit-p1p2
- **repoKey**: packages-47028b7a925e
- **routeId**: fix-three-repo-audit-p1p2-FLOW-AUDIT-P1P2-PACKAGES
- **flowId**: FLOW-AUDIT-P1P2-PACKAGES
- **title**: OpenWrt packages P1/P2 audit fixes
- **branchOrHead**: fix/three-repo-audit-p1p2
- **planSource**: Three-repo audit + cross-repo red-team review (848f2964)
- **baselineCommit**: 173e8e94c80ea0a999498380c1b8f14214e3bda0
- **handoffRef**: 无（运行期活跃台账）
- **createdAt**: 2026-12-11T17:28:29+08:00
- **updatedAt**: 2026-12-11T17:29:00+08:00

## 规划路径与目标

- **本次目标**：在隔离 worktree 中修复 OpenWrt `packages` 仓库已确认的 P1/P2 及跨仓红队审查缺陷（`mwan3.user`、`zerotier-fw4`、`tailscale.init`、`mosdns.sh`），完成真实语法与沙盒执行验证并经 §27+§32 四重门禁合入 `openwrt-21.02`。
- **执行路径拆解**：① 新建隔离 worktree 并确保 `worktree-commit-guard` → ② 修复 P1-9/P2-5/P2-4 (`mwan3.user`)、P1-10/P1-11 (`zerotier-fw4`)、P1-12/P1-2 (`tailscale.init`)、P1-13 (`mosdns.sh`) → ③ 执行 `sh -n`、跨形态沙盒行为与并发/重启回归测试并清理 `/tmp` → ④ 更新本 worktree 隔离 `TODO.md`、执行 9 字段提交、`check-pre-merge --fetch`、ff-only 合入并推送主干。
- **范围边界与完成定义**：仅改动 `net/mwan3/files/etc/mwan3.user`、`net/zerotier/files/usr/bin/zerotier-fw4`、`net/tailscale/files/tailscale.init`、`mosdns/luci-app-mosdns/root/usr/share/mosdns/mosdns.sh` 与本 worktree 隔离 `TODO.md`；不触碰 `.DS_Store` 或无关文件；全部脚本通过 `sh -n`、`git diff --check`、全量沙盒回归测试及 `worktree-commit-guard` 四重门禁。

## 任务闭环追踪表

| 任务ID | 任务项 | 所属阶段/路径 | 状态 | 依赖/前置 | 验收标准 | 真实证据 / 原因与解除条件 | 更新时间 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| T-01 | [P1-9 + P2-5 + P2-4] 修复 `net/mwan3/files/etc/mwan3.user` PATH 导出、shadowsocksr failover 动作、debounce 合并与并发脏标记重跑 | 阶段1-mwan3修复 | 已完成 | 无 | `env -i` 导出 PATH；`shadowsocksr` 调用 `restart` 并尊重 `/var/etc/ssrplus/stopped`；2s debounce 内突发事件合并为 1 轮，reload 期间尾随事件补跑 1 轮且上限 5 轮 | `sh -n` RC=0；沙盒实测 `env -i` 导出 PATH、burst 合并 1 pass/4 calls、mid-reload 补跑 2 passes/8 calls、storm 上限 5 passes 全绿 | 2026-12-11T17:29:00+08:00 |
| T-02 | [P1-10 + P1-11] 修复 `net/zerotier/files/usr/bin/zerotier-fw4` 关闭 `fw_allow_input` 退出码及全量 `--wait=10` | 阶段2-zerotier修复 | 已完成 | 无 | `fw_allow_input=0` 返回 RC=0（联动 `init.d/zerotier` `service_started()` 返回 0）；全部实时与持久化 `iptables`/`ip6tables` 规则及 NAT 探测均携带 `--wait=10` | `sh -n` RC=0；沙盒实测 `fw_allow_input=0` 时 `zerotier-fw4 -s` 与 `service_started()` 均 RC=0，`fw_allow_input=1` 30 次实时调用与 14 条持久化规则均含 `--wait=10` 且 `zerotier.include` 回放 RC=0 | 2026-12-11T17:29:00+08:00 |
| T-03 | [P1-12 + P1-2] 修复 `net/tailscale/files/tailscale.init` 持久化退出节点防火墙哨兵与安全恢复 | 阶段3-tailscale修复 | 已完成 | 无 | 哨兵路径持久化至 `/etc/tailscale/exit_node_fw_state`（与 `luci` `tailscale_helper` 一致）；无哨兵不改防火墙不重载；有哨兵用 `IFS='=' read -r` 无 `eval` 恢复 `defaults.forward` 与 `lan->wan enabled`，`uci commit` 后删哨兵并重载 | `sh -n` RC=0；沙盒实测 Case A（无哨兵不动配置不重载）、模拟重启清空 `/var/run` 后 Case B/C 正确恢复并删除持久化哨兵、Case D 防 shell 注入与无尾换行均全绿 | 2026-12-11T17:29:00+08:00 |
| T-04 | [P1-13] 修复 `mosdns/luci-app-mosdns/root/usr/share/mosdns/mosdns.sh` `adlist_update()` 锁目录创建 | 阶段4-mosdns修复 | 已完成 | 无 | `adlist_update()` 子 shell 执行 `exec 6>/var/lock/mosdns_adlist_dir.lock` 前补齐 `mkdir -p /var/lock 2>/dev/null` | `sh -n` RC=0；沙盒模拟 `curl` 后删除 `/var/lock`，`adlist_update` 重建锁目录并原子切换 `adlist/ads.txt` 与 `.ad_source`（RC=0） | 2026-12-11T17:29:00+08:00 |
| T-05 | 全量语法/差异/沙盒回归验证与 `/tmp` 沙盒清理 | 阶段5-验证收口 | 已完成 | T-01, T-02, T-03, T-04 | 5 脚本 `sh -n` 通过、`git diff --check` 零告警、全部沙盒测试 100% 通过、无 `/tmp` 残留 | 全部 `sh -n`（5/5）与 `git diff --check` 通过；全量回归测试 100% PASS；`ls` 确认 `NO_TMP_LEFTOVERS` | 2026-12-11T17:29:00+08:00 |

## 路径变更与追加记录

| 时间 | 变更类型 | 涉及任务ID | 变更原因 |
| --- | --- | --- | --- |
| 2026-12-11T17:28:29+08:00 | 初始化 | ALL | 规划路径落盘建立本 worktree 隔离 TODO 台账 |
| 2026-12-11T17:29:00+08:00 | 纳入红队修复 | T-01, T-03 | 采纳独立跨仓红队审查（848f2964）发现的 P1-2（哨兵迁至持久化 `/etc/tailscale/exit_node_fw_state`）与 P2-4（`sleep 2` 置于消费 `$DIRTY_FILE` 之前实现突发合并）并完成回归验证 |

## 闭环审计摘要

- **状态统计**：待执行 `0` | 进行中 `0` | 待验证 `0` | 验证失败 `0` | 待审核 `0` | 受阻 `0` | 已冻结 `0` | 已完成 `5` | 已取消 `0`
- **最近一次 `todo_guard.py audit` 结果**：`PASS`（`todo_guard.py audit --route fix-three-repo-audit-p1p2-FLOW-AUDIT-P1P2-PACKAGES --strict-closed`，`total=5 open=0`，2026-12-11T17:29:15+08:00）
