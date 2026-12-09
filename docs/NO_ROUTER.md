# 没有路由器：在电脑上实现自动认证

很多人只有一台电脑、没有常开的路由器。这个方案不需要额外硬件：**把脚本放在持有
校园网出口的那台设备上**，由它来维持会话。

## 1. 原理

- 门户按**来源 IP** 认证。谁发起的登录，就维持那个出口 IP 的会话。
- **电脑直连校园网**（有线或校园 Wi-Fi）：脚本维持电脑自己的会话。电脑上网不受影响。
- **电脑开“移动热点”**：热点下的手机/平板经过电脑 NAT，共用电脑的出口 IP，所以脚本
  同时保住了整屋设备——但电脑必须开机，休眠/关机就断。
- **手机单独连校园网**：本方案覆盖不到。不建议在手机上跑自动化脚本（没有稳定的脚本
  环境，第三方自动化工具也可能违反学校规定）。这种情况还是需要一个常开的设备。
- 如果电脑在**手机热点**后面：出口是手机的 IP，脚本在电脑上无法维持手机的会话。

## 2. Windows（推荐，beta）

### 2.1 准备

1. 拿到门户地址（如 `http://172.30.21.100`）。
2. 拿到 `nasId`：断网时用浏览器打开任意 HTTP 站点，会被重定向到
   `…/login.html?acip=…&nasId=NN&ip=…`，`NN` 就是。填错会一直报“设备IP不在线”。
3. 下载 `bin/portal_autologin.ps1`，放到一个固定目录（例如
   `%APPDATA%\campus-portal-autologin\portal_autologin.ps1`）。要用计划任务或
   `%APPDATA%` 带 EFS 加密时，改用 2.5 的非 EFS 运行时目录。

### 2.2 保存账号

```powershell
powershell -ExecutionPolicy Bypass -File "%APPDATA%\campus-portal-autologin\portal_autologin.ps1" setup
```

密码用 Windows DPAPI 加密，只有当前 Windows 用户能解密；不会写进脚本或日志。

### 2.3 验证（只读）

```powershell
powershell -ExecutionPolicy Bypass -File "%APPDATA%\campus-portal-autologin\portal_autologin.ps1" status -NoProxy
```

- `-NoProxy`：本次进程绕过系统代理直连门户。**如果你的代理软件把门户也代理了，
  不加这个参数会超时**；更彻底的做法是在代理软件里给门户 IP/学校域名加 DIRECT。
- 电脑**直连**校园网时，可再加 `-SendClientInfo`，把本机 IPv4/MAC 一起发给门户
  （NAT 后面不要用，那个 IP/MAC 不是 NAS 看到的）。

### 2.4 定时执行（隐藏窗口）

每 3 分钟跑一次，没有控制台弹窗。先放一个 VBS 启动器：

```vbs
' %APPDATA%\campus-portal-autologin\run-hidden.vbs
Dim sh, fso, base, cmd
Set sh = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
base = fso.BuildPath(sh.ExpandEnvironmentStrings("%APPDATA%"), "campus-portal-autologin")
cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & _
      fso.BuildPath(base, "portal_autologin.ps1") & """ run -NoProxy"
sh.Run cmd, 0, False
```

注册任务（当前用户，登录后运行，每 3 分钟）：

```powershell
schtasks /Create /SC MINUTE /MO 3 /TN "CampusPortalAutoLogin" ^
  /TR "wscript.exe \"%APPDATA%\campus-portal-autologin\run-hidden.vbs\"" ^
  /F
```

开机/登录即恢复一轮（可选）：把 `/SC MINUTE` 的任务再加一个“登录时”触发器，或另建
`/SC ONLOGON` 任务指向同一个 VBS。

> 关闭电脑或休眠 = 停止保活；唤醒后的下一轮会补登录。

### 2.5 只在电脑明确连上校园 Wi-Fi 时动作（WiFi 模式）

电脑同时有有线和 Wi-Fi 时，脚本只在 **Wi-Fi 是唯一的物理出口** 时自动认证；
只要还插着 R3G 有线（或任何其它物理默认路由），就完全不动作。这是 2026-12-07
用户明确要求的：不在 ISP Wi-Fi 上时绝不能用，否则可能顶掉 R3G/手机等已有会话。

`config.json`：

```json
{
  "portalUrl": "http://172.30.21.100",
  "username": "…",
  "nasId": 0,
  "campusSsids": ["WHUT-ISP"],
  "probeUrl": "http://connect.rom.miui.com/generate_204",
  "mode": "wifi"
}
```

Wi-Fi 模式默认探测 Wi-Fi 网关（`http://<wifi 默认网关>/`），不再依赖 `probeUrl`；
只有本机 mock 测试时才加可选的 `"wifiProbeUrl": ".../generate_204"`。
`nasId` 留 0 表示从 BRAS 重定向自动解析。默认只启用 `WHUT-ISP`；`WHUT-WLAN`/`WHUT-WLAN1`
需要手动加回白名单，且仍受下面的 Wi-Fi-only 门控约束。

可选再加一层本机网关守卫（R3G 的 LAN IP/MAC）：

```json
"skipWhenGatewayIp": "192.168.1.1",
"skipWhenGatewayMac": "EC:41:18:50:A3:98"
```

动作条件（全部满足，否则直接退出：不探测、不登录、不写日志）：

1. 当前 SSID 在 `campusSsids` 里（默认只有 `WHUT-ISP`）；
2. Wi-Fi 网卡是**最优物理默认路由**（`RouteMetric + InterfaceMetric` 最小；忽略 Mihomo 等 TUN/虚拟网卡）；
3. **没有任何其它物理网卡持有默认路由**（`wiredDefault=False`）；插着 R3G 有线时直接退出；
4. 到门户的路由不经过真实的其它有线网卡（走 TUN 或 Wi-Fi 都可以）；
5. 如果配置了 `skipWhenGatewayIp/Mac`，本机有线侧能到达该网关时也退出。

第 2、4 条是 2026-12-07 修正的：Mihomo TUN 会占据 `0.0.0.0/0` 和到门户的路由
（`portalIf=79`），原来“门户必须走 Wi-Fi”会让脚本永远不动作。第 3 条是用户同日
追加的硬约束：宁可在有线并存时不自动认证，也不能冒顶掉其它设备的风险。2026-12-07
插着 R3G 实测：Wi-Fi 已连 `WHUT-ISP` 时 `primary=False wiredDefault=True skipGw=True`，
2 分钟兜底任务 `LastResult=0`，日志长度不变。

`status` 会显示：

```text
wifi: ssid=WHUT-ISP ip=10.77.89.187 … campus=True primary=False gw=10.77.255.254 portalIf=9 bestPhysical=9 wiredDefault=True portalWired=False skipGw=True
```

只有拔掉 R3G 有线、只剩 Wi-Fi 时才会出现 `primary=True`，此时才探测/登录。

在线时网关探测可能是 `unreachable`（BRAS 不再返回登录重定向），脚本以门户
`/api/account/status` 为准，不会因此重登录。

#### 在线判断与 BRAS 重定向

1. 先查 `/api/account/status`：`code=0` 且 `online.UserIpv4` 等于本机 Wi-Fi IP → 在线，退出。
   若在线但 IP 不是本机（例如查到了 R3G 的会话）→ 记日志并退出，不登录。
2. 离线时才探测 **Wi-Fi 网关** `http://<wifi 默认网关>/`（在 Wi-Fi 子网内，绕过 TUN）。
   BRAS 返回 302，`Location` 形如
   `http://172.30.21.100/api/r/52?userip=10.77.89.187&acip=172.30.1.223&acname=WHUT-Bras-ME60-A`。
3. 从路径 `/api/r/(\d+)` 解析 `nasId`（WHUT-ISP 为 **52**），从 `userip` 取本机 Wi-Fi IP，
   再登录。2026-12-07 实测：nasId=52 登录成功，2 秒后状态在线（当时是旧门控、有线并存；
   新门控下该场景已禁止，登录链路本身不变）。

#### 运行时目录与 EFS

`%APPDATA%` 可能带 EFS 加密（文件属性 `Encrypted`）。计划任务的 `wscript.exe`
在任务上下文里读不了这种文件，表现为任务一直 “Running” 却没有输出。
把运行时放到**非 EFS** 的固定目录，并用 `-StateDir` 指过去：

```text
E:\WLAN\campus-portal-autologin-runtime\
  portal_autologin.ps1   # 从仓库 bin\ 复制
  config.json
  secret.txt             # DPAPI，只有当前用户能解
  run-hidden.vbs
```

`run-hidden.vbs`（绝对路径，隐藏窗口）：

```vbs
Dim sh
Set sh = CreateObject("WScript.Shell")
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File ""E:\WLAN\campus-portal-autologin-runtime\portal_autologin.ps1"" run -NoProxy -StateDir ""E:\WLAN\campus-portal-autologin-runtime""", 0, False
```

> 更新脚本时要把新的 `portal_autologin.ps1` 重新复制到运行时目录；任务指向的是这个副本。

#### 计划任务（Wi-Fi 关联 + 兜底）

- `CampusPortalAutoLogin`：`Microsoft-Windows-WLAN-AutoConfig/Operational` 事件 **8001**（关联成功）触发；
- `CampusPortalAutoLoginKeepalive`：每 **2 分钟**兜底。

```powershell
schtasks /Create /SC ONEVENT /EC "Microsoft-Windows-WLAN-AutoConfig/Operational" ^
  /MO "*[System[EventID=8001]]" /TN "CampusPortalAutoLogin" ^
  /TR "wscript.exe \"E:\WLAN\campus-portal-autologin-runtime\run-hidden.vbs\"" /F
schtasks /Create /SC MINUTE /MO 2 /TN "CampusPortalAutoLoginKeepalive" ^
  /TR "wscript.exe \"E:\WLAN\campus-portal-autologin-runtime\run-hidden.vbs\"" /F
```

两个任务都用当前用户、普通权限；不需要管理员，也不会弹 UAC/终端窗口。

任务默认带电池限制，笔记本用电池时不会运行；建好后清掉：

```powershell
foreach ($n in 'CampusPortalAutoLogin','CampusPortalAutoLoginKeepalive') {
  $t = Get-ScheduledTask -TaskName $n
  $s = $t.Settings
  $s.DisallowStartIfOnBatteries = $false
  $s.StopIfGoingOnBatteries = $false
  $s.StartWhenAvailable = $true
  Set-ScheduledTask -TaskName $n -Settings $s | Out-Null
}
```

脚本文件要保存为 **UTF-8 with BOM**。PowerShell 5.1 会把无 BOM 的 UTF-8 当 GBK 读，
旧版里的中文正则（`设备IP不在线`）因此匹配不到；当前实现改用 `[char]` 拼码点，双保险。

#### Wi-Fi 常见的 `设备IP不在线`

`WHUT-ISP` 的 BRAS 偶尔还没有登记这台设备的 Wi-Fi 会话，第一次登录会返回
“您的设备IP不在线，请断开网络重新连接后再次登陆”。脚本会：

- 记一次失败，退避 5 分钟；
- 断开并重连 Wi-Fi（15 分钟内最多一次）；
- 下一轮重新探测、重新登录。

仍反复失败时，核对 BRAS 重定向 URL 里的 `nasId`。WHUT-ISP 的重定向把它放在路径
`/api/r/52`，脚本会解析；2026-12-07 实测 Wi-Fi 的 NAS 也是 **52**（与 R3G 有线相同）。

## 3. Linux / macOS

用同一个 shell 脚本（`bin/portal_autologin.sh`，需要 `nc`；HTTPS 门户需要 curl 变体）：

```sh
PORTAL_HOST=172.30.21.100 PORTAL_CONF=$HOME/.config/campus-autologin/login.conf \
  sh portal_autologin.sh status
```

- Linux：`crontab -e` 加 `*/3 * * * * PORTAL_HOST=… sh /path/portal_autologin.sh run`。
- macOS：`launchd` 定时（StartInterval 180）或 `cron`。
- 凭据文件用 `bin/portal_set_credentials.sh` 交互写入（600）。

## 4. 让门户不被代理

- 这是“电脑上不工作”的最常见原因：代理软件把 `172.30.x.x` 或学校域名送进了海外节点，
  门户按来源 IP 重置，表现为超时/打不开。
- 二选一：
  1. PowerShell 版加 `-NoProxy`（进程级绕过）；
  2. 在代理软件里加规则：门户 IP 段、校园 WAN 网段、学校域名 → DIRECT。
- 浏览器手动登录时同理：先关代理，或给浏览器加同样的直连规则。

## 5. 常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| 打开门户超时 | 代理软件拦截 | `-NoProxy` 或加 DIRECT |
| `login rejected … 您的设备IP不在线` | nasId 错 / 在线时重复登录 / Wi-Fi 会话未登记 | 核对 BRAS URL 的 nasId；脚本已避免在线登录；Wi-Fi 下会断开重连（15 分钟最多一次） |
| `portal requires a captcha` | 学校要求验证码 | 人工登录一次；不破解 |
| 睡眠后断网 | 保活停止 | 唤醒后下一轮恢复；或让电脑常开 |
| 手机和电脑互相踢下线 | 账号单设备限制 | 校园策略，脚本无法规避 |

## 6. 限制

- 只有跑脚本的电脑（及其热点）受益；手机单独连校园网时不受保护。
- 802.1X/专有客户端认证不适用。
- 电脑必须开机，且不能休眠到断网。
- 是否允许自动登录取决于学校规定。
