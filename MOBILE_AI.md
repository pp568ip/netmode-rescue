# 给移动端 AI 的说明（netmode 网络救援）

> 这个文件就是给手机上的 AI 看的。你可以把**整份**丢给它，也可以只丢第 2 节那一小段。
>
> 仓库：https://github.com/pp568ip/netmode-rescue
> 手册网页（手机可直接打开，不需要 AI）：https://pp568ip.github.io/netmode-rescue/
> 单文件全量知识（AI 若可联网，让它读这个）：https://raw.githubusercontent.com/pp568ip/netmode-rescue/main/PASTE_TO_AI.md

---

## 1. 这是什么

一台 Windows 11 电脑的网络救援知识库。环境是：

- Clash Verge Rev + mihomo 内核（Service 模式）
- 两种模式：**vps**（越南出口，TUN 开 + 虚拟网卡 `Meta` 是 Up）／**daily**（日常直连，TUN 关）
- 本地有工具 `netmode`（`mode.ps1` / `diag.ps1` / `rescue.cmd` / `netfix.cmd`）负责切模式和体检

设计目的：**当电脑连不上网、手边只有手机时，让手机上的 AI 能照着指挥恢复。**

---

## 2. 最短提示词（直接粘这段给 AI）

```
我电脑现在上不了网，我只有手机，只能拍照给你看。

仓库里有完整救援知识库，你能联网的话先读这个：
https://raw.githubusercontent.com/pp568ip/netmode-rescue/main/PASTE_TO_AI.md

规则：
1. 一次只给我一条 PowerShell 命令，等我拍输出给你，再给下一条。
2. 先只读，后写入。改网络之前必须先有一条只读命令确认现状。
3. 拿不准就说"不知道，还需要一条证据"，绝对不许猜。

三条必须记住的事实：
- 内核里 tun.enable=true 不代表 TUN 在工作，要另外查 Windows 网卡状态（可能是 Disabled）。
- 解析出 198.18.x / 198.19.x 是 fake-ip，在 TUN 网卡 Up 时这是正常的，不是污染。
- 普通权限下改内核配置会返回"成功"但网卡不会变，这叫假成功，要管理员。

绝对禁止我做的事：把网卡 DNS 改成 198.18.0.2、一次启用所有虚拟网卡、netsh winsock reset。

修好的标准：curl https://ipinfo.io/ip 返回 IP，且这个 IP 是想要的（越南 / 本地），且浏览器能打开网页。

先问我一句：你要的是"越南出口"还是"能上网就行"？
```

---

## 3. AI 不能联网时怎么办

把 `PASTE_TO_AI.md` 的**全文**粘给它（约 27 KB / 1 万多字）。
链接：https://raw.githubusercontent.com/pp568ip/netmode-rescue/main/PASTE_TO_AI.md

粘不全就退一步：只粘第 2 节那段提示词 + 你拍照，靠照片定位也能修掉八成故障。

---

## 4. 完全没有 AI 的时候

手机浏览器直接打开：

**https://pp568ip.github.io/netmode-rescue/**

深色、可折叠、纯静态，飞机上也能看（打开过后有缓存）。按第 1 节 → 第 2 节 → …顺序做，**能做上网就停**。

---

## 5. 拍照该拍什么（按有用程度排序）

| 优先级 | 拍什么 | 作用 |
|---|---|---|
| 1 | `ping -n 2 223.5.5.5` 和 `ping -n 2 www.baidu.com` 的结果 | 立刻分清是 IP 层还是 DNS 层 |
| 2 | `Get-NetAdapter` 的输出 | 一眼看出 `Meta` 是不是 `Disabled` |
| 3 | Clash Verge 主界面（能看到服务状态和 TUN 开关） | 判断服务 / 内核 |
| 4 | netmode 面板（L1~L4 那一整页） | 直接定位到某层 |
| 5 | 浏览器报错页 | `ERR_NAME_NOT_RESOLVED` 和 `TIMED_OUT` 指向完全不同的层 |

截图快捷键 `Win + Shift + S`；命令窗口拖大一点，别让行被截断。

---

## 6. 仓库里都有什么

| 文件 | 内容 |
|---|---|
| `PASTE_TO_AI.md` | **单文件全量版**，粘一次就够 |
| `index.html` | 手机排版手册（Pages 首页就是它） |
| `00_手机AI救援总知识库.md` | 自包含总库：状态表、Fake-IP 判定、恢复动作 R1~R7、五条禁令 |
| `01_当前工程与网络环境.md` | 系统组成、路径、哪些值不能动 |
| `02_正常状态参考表.md` | 10 个场景 × 逐项对照 |
| `03_历史故障案例库.md` | 15 个真实故障，每个 12 段 |
| `04_网络诊断决策树.md` | 12 层顺序 + 从截图直接定位 |
| `05_命令速查与操作风险.md` | 每条命令标只读/管理员/断网/撤销 |
| `06_完全离线紧急恢复手册.md` | 风险从低到高，手把手 |
| `07_最新Bug修复与测试报告.md` | 修了什么、27 项测试、还剩什么没测 |
| `08_手机AI启动提示词.md` | 提示词（含精简版） |
| `09_知识库版本与更新记录.md` | 版本与更新流程 |
| `source/` | 脱敏后的核心 PowerShell 脚本 |

---

## 7. 安全说明

- 仓库是 **Public**，但已脱敏：**没有**密码、UUID、私钥、订阅、账号。
- 服务器出口 IP、端口、家庭宽带 IP、校园网网关与门户地址**全部替换为占位符**。
- 因此：**不能**靠这个仓库去推真实服务器地址。真实凭据只在本机 `claude-setup\server.txt`。

---

## 8. 一句话总结

**电脑坏了 → 手机打开 https://pp568ip.github.io/netmode-rescue/ 照着做，或者把上面第 2 段粘给 AI 让它指挥你。**
