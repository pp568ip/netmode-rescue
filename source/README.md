# source/ — 脱敏后的核心源码

这些文件是 `C:\Users\peter\netmode` 在 **V3.2（2026-12-03）** 的一个快照，用于排障时对照逻辑。
**不是可运行的完整副本**（缺 `logs\`、`backups\`、`tests\` 的其他文件与 `docs\`），只用来读。

## 脱敏处理

| 原值 | 现为 |
|---|---|
| VPS 出口 IP（越南那台主机的公网地址） | `<VPS_EXIT_IP>` |

其余内容与生产文件**逐字节一致**（UTF-8 无 BOM）。

**未写入的敏感值**（本来也不在这些脚本里，都在 `claude-setup\server.txt`）：
VLESS UUID、REALITY 公私钥、Hysteria2 密码、订阅链接、校园网账号。

## 文件说明

| 文件 | 行数级 | 职责 |
|---|---|---|
| `mode.ps1` | 862 | 切模式主流程：预检 → 权限预告 → 快照 → 分步执行 → 断言 → 失败回滚 |
| `lib\core.ps1` | 1662 | 公共库：内核 API（命名管道）、网卡/DNS/路由采集、`Repair-TunNic`、`Test-ModeAssert` |
| `diag.ps1` | 443 | 分层体检 L1~L4 |
| `repair.ps1` | 581 | 18 个修复动作，每个标明是否需 UAC |
| `rescue.ps1` | 1187 | 紧急恢复；`Step-Verify` 是四层结账的核心 |
| `gui.ps1` | 1054 | WinForms 面板（含 `needsAdmin` 呈现） |
| `lib\elevate.ps1` | 278 | 提权脚本，**必须纯 ASCII** |
| `netfix.cmd` / `rescue.cmd` / `rescue-admin.cmd` | — | 入口批处理 |
| `test-v32.ps1` | 515 | V3.2 专项 27 项测试（全 mock） |

## 读代码时值得先看的几处

1. `lib\core.ps1` → `Repair-TunNic`：六态处理，以及"非管理员在 Disabled 时立刻返回、零内核修改"的那段早退。
2. `lib\core.ps1` → `Get-SystemFacts`：`DnsFake` 与 `DnsFakeTun` 的分家（`-not $_.IsTun`）。
3. `lib\core.ps1` → `Test-ModeAssert`：`EgressInjected` 显式标记的用法。
4. `mode.ps1` → vps 分支的「隧道网卡」步骤：`Repair-TunNic` 失败后如何走既有回滚。
5. `mode.ps1` → 6 处 `return $result`：为什么每处都要回填 `NeedsAdmin`。

## 三条读代码时的陷阱

- **`Invoke-Mihomo` 返回的 hashtable 只有 `Status` 和 `Body`**，没有 `Ok`/`Error`。判断必须 `if ($r.Status -ne 200)`。
- **`$steps` 是 `List[object]`**，`$steps.Contains('名字')` 永远 false；要用 `@($steps | Where-Object { $_.Name -eq '...' }).Count`。
- **动作型调用必须 `$null = ...`**：`Enable-NetAdapter` 的返回值漏进管道会让函数输出数组化，`if ($obj.Ok)` 退化成"非空即真"（V3.2 就是被这个坑过）。
