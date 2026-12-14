# dsh-plugin-nsguard

Windows 注册表命名空间守卫。它撤掉应用擅自塞进下面这些位置的条目：

- `HKCU` / `HKLM` / `HKLM\SOFTWARE\WOW6432Node` 下的
  `Microsoft\Windows\CurrentVersion\Explorer\{MyComputer|Desktop|NetworkNeighborhood|ControlPanel}\NameSpace`

规则：

1. 安装时抓一份基线，基线里的条目永远不动（系统自带、已有条目）。
2. 之后任何**新增**子键都会被秒级撤销：先 `reg export` 到隔离区，再删链接键，CLSID 不动。
3. 白名单（`nsguard_whitelist add <id>`）里的条目不会被撤销。
4. 所有动作写 `%LOCALAPPDATA%\NsGuard\logs\guard.jsonl`。

工具：`nsguard_install` / `nsguard_uninstall` / `nsguard_status` / `nsguard_scan` /
`nsguard_clean_dead` / `nsguard_whitelist`。

守卫本体通过登录自启的计划任务（最高权限）运行；只撤用户态新增项，真正“拦截”需要内核驱动，
见 `docs/DETAIL.md`。

> 安装或更新插件后，如果 `nsguard_*` 工具的输出显示不完整，重启 DSH（或新开一个对话）即可——
> 运行中的会话会缓存已加载插件的工具输出契约。守卫本体（计划任务）不受影响。
