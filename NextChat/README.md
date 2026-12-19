# NextChat 源码备份

备份日期为 2026-12-20，上游仓库为 [ChatGPTNextWeb/NextChat](https://github.com/ChatGPTNextWeb/NextChat)。

| 源码目录 | 上游提交 | 文件数 | Git 目录对象 |
| --- | --- | ---: | --- |
| [main](./main/) | [`1d3dc3315129`](https://github.com/ChatGPTNextWeb/NextChat/commit/1d3dc331512929a4b1d3e82354e72acce33b5c7a) | 423 | `098b940817e40e87b061a0b3add3e97a80d3c296` |
| [v2.16.1](./v2.16.1/) | [`557a2cce3577`](https://github.com/ChatGPTNextWeb/NextChat/commit/557a2cce357749c6fb3176d42e03ff6f7de4d355) | 395 | `afa8c4292ef18908e509d5f48d693a954fce29bc` |

两份源码快照均包含原项目的 LICENSE 和隐藏文件。快照不自动更新，不含上游的完整提交历史、Issues 或发行版安装包。

## 恢复源码

在本仓库的本地副本中运行以下命令，导出所需版本。每个 ZIP 的根目录就是对应项目的根目录。

```sh
git fetch origin refs/heads/backup/nextchat-20261220
git archive --format=zip --output=NextChat-main.zip FETCH_HEAD:NextChat/main
git archive --format=zip --output=NextChat-v2.16.1.zip FETCH_HEAD:NextChat/v2.16.1
```

运行 `git rev-parse FETCH_HEAD:NextChat/main` 或 `git rev-parse FETCH_HEAD:NextChat/v2.16.1`，可与表内的 Git 目录对象标识核对。
