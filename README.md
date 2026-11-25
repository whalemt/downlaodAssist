# downlaodAssist

一个 PowerShell 大文件下载器，专治“浏览器/单线程下不动、下到一半断流”的源站（实测对象：微软官方 Windows 11 ISO 8.49 GB）。

## 特性

- 多线程分段下载，分段内再切片请求，降低单连接被源站掐断的概率
- 支持断点续传，重复运行不会从头下载
- 长时间无进展自动重连，不会死等
- 分段大小校验、合并后 SHA256 校验
- 运行中实时回显日志和进度（百分比 / 已下 MB / 速率 / 剩余时间）
- Windows 自带 PowerShell 5.1 与 PowerShell 7 均可运行，依赖系统自带 `curl.exe`

## 快速开始

1. 把下载直链保存到本地 `sourceUrl.txt`（该文件含时效签名，已被 `.gitignore` 排除，不会提交）。
2. 打开 `通用分段下载.ps1`，修改开头配置区的 `UrlFile`、`OutFile`、`PartDir`、`LogFile` 等路径。
3. 执行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File ".\通用分段下载.ps1"
```

也可以直接用命令行参数覆盖配置：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\通用分段下载.ps1 -Url 'https://example.com/file.iso' -OutFile 'D:\file.iso' -Segments 12 -Workers 12 -ChunkMB 4
```

完整参数、后台运行方式和进度说明见 [使用说明.md](使用说明.md)。

## 文件

| 文件 | 作用 |
|---|---|
| `通用分段下载.ps1` | 主脚本 |
| `使用说明.md` | 使用说明与参数解释 |
| `参考执行脚本.txt` | 本机参考执行命令 |
| `支持断点续传.jpg`、`支持断点续传2.jpg` | 运行效果截图 |
