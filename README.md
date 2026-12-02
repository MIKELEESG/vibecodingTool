# Git 工具箱（团队版）

把日常 git 命令变成按钮，新电脑三分钟配好环境。

## 目录里都有啥

| 文件 | 作用 |
| --- | --- |
| `部署环境.bat` | **新电脑第一步**，双击它装 Git、配身份、生成 SSH 密钥 |
| `启动Git面板.bat` | 双击打开可视化面板 |
| `配置GitHub身份.bat` | 要往 GitHub 推代码时跑一次，配一套独立的个人身份 |
| `install.ps1` | 部署脚本本体，可带参数静默跑 |
| `setup-github.ps1` | GitHub 身份隔离脚本，可带 `-DryRun` 先看要改什么 |
| `GitPanel.ps1` | 面板本体 |
| `team-config.json` | 团队统一配置，改这个不用改代码 |

## 新同事上手三步

1. 把整个 `git-toolkit` 文件夹拷到本地（或直接跑共享盘那份）
2. 双击 `部署环境.bat`，按提示填姓名、邮箱、GitLab 地址
3. 脚本会把公钥复制到剪贴板，去 GitLab 的 **Preferences → SSH Keys** 粘贴保存，回来按回车测试

然后双击 `启动Git面板.bat` 就能用了。

## 面板能干啥

- **拉取**：默认 `git pull --rebase --autostash`，本地有改动也不会被挡
- **提交 / 提交并推送**：自动 `git add -A`，说明空了会拦截
- **推送**：分支没关联远端时自动 `push -u origin 分支名`
- **切分支**：下拉选，有未提交改动会先提醒
- **初始化仓库**：对已有文件夹执行 `git init`
- **全部暂存 / 取消暂存**：`git add -A` / `git reset HEAD -- .`
- **新建分支 / 合并分支 / 删除分支 / 打标签**
- **获取更新**：只 `git fetch origin`，不自动合并
- **撤销提交**：`reset --soft HEAD~1`，改动留在工作区，不丢代码
- **撤销修改**：丢弃全部未提交改动，要手打 `DISCARD` 才执行，防误点
- **储藏 / 恢复储藏**：`stash push -u` / `stash pop`
- **冲突文件**：列出冲突文件并用编辑器打开
- **查看日志**：图形化提交线
- **克隆仓库**：列出公司 GitLab 上你名下的所有项目，勾一个直接拉下来
- **推送到…**：仓库挂了多个远端时，弹出菜单选推哪个，不会糊里糊涂推错地方
- **防误推钩子**：给当前仓库装一个 `pre-push`，身份和远端对不上就硬拦

状态栏会显示 `origin → 主机名`，一眼就能看出这个仓库归谁。

## 公司仓库和 GitHub 怎么分开

原则一句话：**目录分家，身份跟着目录走，钩子兜底。**

1. 公司代码放 `D:\workCode\`，个人代码放 `D:\github\`
2. 双击 `配置GitHub身份.bat`，填 GitHub 用户名和个人邮箱
3. 按提示把公钥加到 GitHub，脚本会自动测试连通
4. 在公司仓库点一次面板的【防误推钩子】

脚本做的事（都会备份原文件，重复跑只更新自己那段标记块）：

- 单独生成 `~/.ssh/id_ed25519_github`，不动公司那把钥匙
- 写 `~/.ssh/config`，让 `github.com` 和 `gitlab.example.com` 各用各的钥匙
- 写 `~/.gitconfig-github`，存个人姓名邮箱
- 在 `~/.gitconfig` 里加 `includeIf`，`D:\github\` 下的仓库自动切个人身份

于是：

| 位置 | 用谁的身份 | 能推哪 |
| --- | --- | --- |
| `D:\workCode\` 等 | 公司邮箱 | 只能推公司 GitLab |
| `D:\github\` 下 | 个人邮箱 | 只能推 GitHub |

先看要改什么不落盘：

```powershell
.\setup-github.ps1 -DryRun
```

**红线**：公司代码、图纸、工艺参数不能推 GitHub。这个脚本只解决技术上的身份串号，合规问题得走审批。

## 克隆仓库怎么用

点【克隆仓库】，第一次会让你配一个 GitLab 访问令牌：

1. 弹窗里点【打开页面】，直接跳到令牌创建页
2. 名字随便填（比如 "git 面板"），权限只勾 **`read_api`** 就够
3. 复制生成的令牌粘回弹窗，点【验证并保存】

令牌用 Windows DPAPI 加密存在 `%APPDATA%\GitPanel\gitlab-token.dat`，只有你这台电脑的这个账号能解开，拷走也用不了。

之后每次打开都会自动列出仓库：

- 上方输入框按名字搜，`只看我参与的` 可以取消掉看更全的范围
- 表格里 **本地** 列显示"已有"的，说明这个目录已经克隆过了，双击会直接打开而不是重复拉
- 克隆路径按 `分组/项目` 层级自动建，例如 `D:\work\backend\order-service`
- 想要 HTTPS 就在下方切到 HTTPS（默认 SSH，配好密钥免密）

## 静默部署（给批量装机用）

```powershell
.\install.ps1 -UserName 张三 -UserEmail zhangsan@company.com -GitLabHost gitlab.company.com -Quiet
```

## 配置说明

`team-config.json`：

```json
{
  "gitlabHost": "gitlab.example.com",
  "gitlabBase": "http://gitlab.example.com",
  "companyEmailDomain": "example.com",
  "cloneRoot": "",
  "cloneProtocol": "ssh",
  "pullArgs": ["pull", "--rebase", "--autostash"],
  "editor": "code"
}
```

- `gitlabBase` 留空就按 `https://gitlabHost` 拼；GitLab 只开 http 或带端口就填完整地址（例如 `http://gitlab.example.com`）
- `companyEmailDomain` 防误推用的公司邮箱域名，这个域名的身份禁止推 GitHub
- `cloneRoot` 留空默认 `%USERPROFILE%\source`，也可以写死成 `D:\work`
- `cloneProtocol` 填 `ssh` 或 `https`
- `pullArgs` 想强制快进就换成 `["pull", "--ff-only"]`
- `editor` 填 `code`（VS Code）或 `notepad`

## 常见问题

**提示 Permission denied (publickey)**
公钥没加到 GitLab，重新跑 `部署环境.bat`，把公钥复制过去。

**git 命令在 cmd 里找不到**
装完 Git 要新开一个终端窗口，旧窗口的 PATH 不会更新。

**pull 一直冲突**
说明有同事改了同一块代码。面板日志里会提示哪些文件冲突，点【冲突文件】打开改完再提交。

**想改脚本**
`GitPanel.ps1` 顶部有 `#region` 分块，加按钮就在 `New-ActionButton` 那一排后面加一行，绑事件照抄现有的。

## 给维护者的提醒

- 所有 `.ps1` 必须存成 **UTF-8 带 BOM**，否则中文在 Windows PowerShell 5.1 里会乱码
- 后台任务走独立 runspace，加新操作请用 `Start-Task` + `$script:Sync` 模式，别在 UI 线程直接跑网络命令
