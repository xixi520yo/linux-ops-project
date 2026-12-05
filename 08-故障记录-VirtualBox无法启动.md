# 08 · 故障记录：VirtualBox 虚拟机全部无法启动

> 发生时间：2026-11-06 20:26 ~ 21:20
> 影响范围：**这台机器上所有虚拟机**都起不来（包括新建的空虚拟机）
> 恢复方式：停用第三方反作弊内核驱动
> 记录人：嘻嘻大王（AI 协助排查）

---

## 一、现象

点「启动」后，虚拟机窗口一闪即逝，弹出：

```
The virtual machine 'yunwei' has terminated unexpectedly during startup
with exit code 1 (0x1).
返回代码: E_FAIL (0x80004005)
组件: MachineWrap
接口: IMachine
```

关键日志（`...\VirtualBox VMs\yunwei\Logs\VBoxHardening.log`）：

```
Error -104 in supR3HardenedWinReSpawn! (enmWhat=5)
Error relaunching VirtualBox VM process: 5
```

`5` = **拒绝访问**。`-104` = **VERR_INVALID_NAME**。

---

## 二、排查过程（按顺序，每一步都排除掉一个可能）

| 步骤 | 检查内容 | 结果 | 结论 |
|---|---|---|---|
| 1 | 虚拟机文件是否损坏 | 新建**空虚拟机**同样失败 | 与虚拟机本身无关，是系统层 |
| 2 | 第三方杀毒软件 | 只有 Windows Defender，且实时保护已关 | 排除 |
| 3 | Defender 受控文件夹 / ASR 规则 | 全部关闭、无规则 | 排除 |
| 4 | VBS / 内核隔离 | 状态 0（关闭） | 排除 |
| 5 | AppInit_DLLs / IFEO 劫持 | 均为空 | 排除 |
| 6 | 用户权限（SeDebugPrivilege 等） | 正常 | 排除 |
| 7 | 系统级 ASLR / DEP / CFG 加固 | 全部默认值 | 排除 |
| 8 | 网络驱动 `VBoxNetLwf` 报错 | 禁用网卡后仍失败 | 排除（是并发症不是病因） |
| 9 | 换成 VirtualBox 7.1 / 6.1 | 三个大版本**全部一样失败** | 排除版本问题 |
| 10 | 系统修复 DISM / SFC | DISM 缺源文件失败，CBS 日志不存在 | 未完成 |
| 11 | **列出所有非微软签名的运行中驱动** | **发现 `MessageTransfer.sys`（完美世界竞技平台）** | **命中** |

### 决定性证据

```
Name             Company              Path
MessageTransfer  PerfectWorld Ltd.    D:\完美\perfectworldarena\plugin\MessageTransfer.sys
```

同时还有一批腾讯 ACE 反作弊驱动（`ACE-BASE.sys` / `ACE-ADVT.sys` 等 14 个服务），
安装于 2026-11-06 17:44 —— **正好在“昨天还能用、今天不能用”的时间点上**。

---

## 三、根因

**游戏反作弊的内核驱动在拦截“以受限身份创建子进程”。**

VirtualBox 启动虚拟机时会做「加固（Hardening）」：把虚拟机进程拆成父子三级，用受限令牌创建，
防止有恶意 DLL 混进来。反作弊驱动恰恰要监控/拦截这类进程创建动作 —— 两边直接对撞。

被拦截的组合正好也能解释另一个毫不相干的现象：
**DSH 的命令行工具在沙箱模式下崩溃（`0xC0000142`）**，换成 `danger-full-access` 就正常 ——
因为沙箱同样要创建受限进程。

> 一个反作弊驱动，同时搞坏了虚拟机和 AI 工具的命令行。

---

## 四、修复步骤

```bash
# 1. 找出所有反作弊驱动（在 Windows PowerShell 里）
Get-CimInstance Win32_SystemDriver | Where-Object { $_.State -eq 'Running' } |
  ForEach-Object { $p = $_.PathName -replace '^\\\?\?\\',''; if (Test-Path $p) { [pscustomobject]@{Name=$_.Name; Company=(Get-Item $p).VersionInfo.CompanyName} } } |
  Where-Object { $_.Company -notmatch 'Microsoft|Windows' }
```

```powershell
# 2. 停用完美世界竞技平台的驱动（⚠️ 停用后该游戏平台无法运行）
sc.exe config MessageTransfer start= disabled    # 设为禁用，开机不再加载
sc.exe stop MessageTransfer                      # 立即停止
```

```powershell
# 3. 停用腾讯 ACE 的 14 个服务（⚠️ 相关游戏无法运行）
#    服务名：ACE-ADVT ACE-BASE ACE-BOOT ACE-GAME ace-game-0 ACE-SSC-DRV64
#            ACE-CORE102706 ACE-CORE10405 ACE-CORE202706 ACE-CORE20405
#            ACE-CORE302706 ACE-CORE30405
#            AntiCheatExpert Protection / AntiCheatExpert Service
foreach ($s in @('ACE-ADVT','ACE-BASE','ACE-BOOT','ACE-GAME','ace-game-0','ACE-SSC-DRV64')) {
  sc.exe config $s start= disabled
  sc.exe stop $s
}
```

```powershell
# 4. 验证：启动一台虚拟机
& "$env:ProgramFiles\Oracle\VirtualBox\VBoxManage.exe" startvm "yunwei" --type gui
```

**结果：启动成功。**

---

## 五、代价与切换方法

| 功能 | 现状 |
|---|---|
| VirtualBox | ✅ 正常 |
| 腾讯 ACE 游戏 | ❌ 不能玩 |
| 完美世界竞技平台 | ❌ 不能玩 |
| 其他软件 | ✅ 不受影响 |

想玩游戏时，把对应服务改回手动并启动：

```powershell
sc.exe config MessageTransfer start= demand    # 改回手动/自动
sc.exe start MessageTransfer                   # 立即启动驱动
```

想回来做项目时：

```powershell
sc.exe config MessageTransfer start= disabled  # 先禁掉
sc.exe stop MessageTransfer                    # 再停掉（关键）
```

> **实测（2026-11-10）：不需要重启电脑。** `stop` 成功之后虚拟机立刻就能启动。
> 只有 `stop` 失败（返回 1062）时才需要重启。


---

## 六、复盘（面试可以讲的点）

1. **先分层，再动手。** 从「虚拟机文件 → 软件版本 → 系统策略 → 内核驱动」四层逐层排除，
   而不是一上来就重装。
2. **用一个“空虚拟机”做对照实验。** 空虚拟机也起不来，立刻把范围从「这台虚拟机」缩小到「整台机器」。
   这是整场排查里最省时间的一步。
3. **两个看似无关的故障，可能是同一个根因。** 命令行崩溃和虚拟机起不来，都是“受限进程创建被拒”。
   能想到把它们放在一起看，靠的是对机制的理解决不是运气。
4. **日志里的错误码要查。** `5` = 拒绝访问、`-104` = VERR_INVALID_NAME、`1058` = 服务被禁用、
   `1062` = 驱动正在使用、`1603` = 安装失败。这几个码这次全用上了。
5. **不要跳步重启。** 内核驱动换文件必须重启，但卸载/安装/重启的顺序错了会白跑好几轮。

---

## 七、遗留项

- [ ] VirtualBox 当前是「跳过 USB 组件」安装的（`ADDLOCAL=VBoxApplication,VBoxNetwork`）。
      本项目用不到 USB 直通，暂时不影响；真要修，重装时勾上 USB 支持即可。
- [ ] 若哪天又启动失败，**第一件事**先查有没有装新的游戏/反作弊。
