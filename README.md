# agy-ssh-launcher

在 Windows 上运行本机 Antigravity CLI，只把该进程的网络请求经 SSH 转发到你有权使用的出口主机。程序、项目文件和对话仍留在本机。

```text
本机 agy → 回环 HTTP CONNECT（Xray）→ 回环 SOCKS5（OpenSSH）→ SSH 主机 → 互联网
```

SSH 或 Xray 退出时，启动器会尝试在原会话端口重建。正在执行的请求可能仍需重试。退出 CLI 后，启动器清理该会话的临时进程。

## 安装前准备

- 本机：Windows PowerShell 5.1、OpenSSH 客户端、已安装的 `agy.exe` 和 `xray.exe`。可用 v2rayN 附带的 Xray，只需要知道文件路径。
- 出口主机：能从本机访问，允许 SSH TCP 转发，并能访问目标服务。用 Tailscale 时，两台机器先加入相应的 tailnet。
- 用 `ssh 用户名@主机` 验证 SSH 主机指纹和公钥认证。启动器使用 `BatchMode=yes` 和 `StrictHostKeyChecking=yes`；若私钥有口令，先把它加入 `ssh-agent`。

## 一键拉取并安装

用有仓库访问权的 GitHub 账号运行 `gh auth login` 后，在 PowerShell 中执行：

```powershell
gh repo clone Wq5881898/agy-ssh-launcher; if ($LASTEXITCODE -eq 0) { powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\agy-ssh-launcher\Install.ps1 }
```

首次安装会询问 SSH 主机、用户名、可选的私钥路径，以及未在 PATH 找到的 Xray 程序路径。默认 SSH 端口是 `22`。命令行方式也支持自定义端口和 `agy.exe` 路径：

```powershell
.\Install.ps1 -SshHost server.example.net -SshUser myuser -SshPort 22 `
  -XrayPath 'C:\Tools\Xray\xray.exe' -IdentityFile "$HOME\.ssh\id_ed25519"
```

省略 `-IdentityFile` 则使用 OpenSSH 默认身份或 `ssh-agent`。已安装的本机 `agy` 仍使用它自己的登录流程。

## 使用和更新

重新打开终端（如果 Herdr 仍持有旧 PATH，重启 Herdr，或直接用完整路径），进入项目目录并运行：

```powershell
agy-ssh
```

也可直接运行 `& "$env:LOCALAPPDATA\agy-ssh-launcher\agy-ssh.cmd"`。在 Git Bash 中用 `agy-ssh.cmd`。现有的 `agy` 命令和 shell profile 不会被覆盖。用 `-NoPath` 安装时，不写用户 PATH，只使用完整路径。

从已克隆仓库运行 `git pull --ff-only`，再运行 `Install.ps1` 即可更新，既有的 `config.json` 会保留。要更换出口，可编辑本地 `config.json`，或重新安装并传入完整的 SSH 参数。默认安装在 `%LOCALAPPDATA%\agy-ssh-launcher`。

每次运行的诊断日志在安装目录的 `logs` 文件夹，含端口、进程 ID、退出码和简短报错。安装后用 `agy-ssh --version` 验证启动，再进入 CLI 发一条简单消息验证模型调用。
