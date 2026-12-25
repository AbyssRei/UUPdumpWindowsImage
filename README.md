# 在 `Github Actions` 上使用 `UUP dump` 自动制作 `Windows 10/11` ISO 镜像

## 说明

1. 本项目的主要目的是：使用 `UUP dump` 自动制作 `Windows 10/11` ISO 镜像
   （使用 `Github Actions` 自动构建）

## 地址

1. 本仓库地址：<https://github.com/AbyssRei/UUPdumpWindowsImage>
2. `UUP dump` 地址：<https://uupdump.net/>

## 目前已构建版本

见 [versions.json](versions.json)——由 CI 每次构建后自动更新，不用手工维护。

## 怎么构建一个版本

触发 `Build ISO` workflow，填下面这些输入。例列取自
<https://uupdump.net/selectlang.php?id=bab760b5-2105-4bd9-ab02-ea89b4f03f2e>
（`Windows 11, version 26H2 (26300.10253)`，amd64）：

| 输入 | 必填 | 取值 | 默认 | 例 | 作用 |
| --- | --- | --- | --- | --- | --- |
| `update_id` | 是 | 页面 URL 里的 `id=` | — | `bab760b5-2105-4bd9-ab02-ea89b4f03f2e` | UUP set id |
| `lang` | 是 | `pack=` | `zh-cn` | `zh-cn` | 语言 |
| `edition` | 是 | `edition=`，大小写无关 | `professional` | `professional` | 基础 edition |
| `virtual_editions` | 是 | `enabled` / `disabled` | `enabled` | `enabled` | 是否创建虚拟 edition |
| `virtual_edition_list` | 否 | 逗号分隔 | 留空 | 留空 | 指定要创建的虚拟 edition；留空用该 edition 支持的全部，`disabled` 时忽略 |
| `updates` | 是 | `default` / `on` / `off` | `on` | `on` | 集成累积更新 |
| `cleanup` | 是 | `default` / `on` / `off` | `on` | `on` | 组件清理 |
| `netfx` | 是 | `default` / `on` / `off` | `on` | `on` | 集成 .NET Framework 3.5 |
| `esd` | 是 | `default` / `on` / `off` | `on` | `on` | ESD 压缩 |

四个构建选项的 `on` / `off` 是强制覆盖，`default` 表示跟随 `UUP dump` 下载页的勾选状态。
默认值是 `on`，也就是四项默认强制开启；该镜像的页面只勾了累积更新，
所以把四项改成 `default` 时提交的是 `updates=1 cleanup=0 netfx=0 esd=0`。

该镜像 `zh-cn` 下的 `professional` 支持 7 个虚拟 edition
（`ProfessionalWorkstation`、`ProfessionalEducation`、`Education`、`Enterprise`、
`ServerRdsh`、`IoTEnterprise`、`IoTEnterpriseK`）。

`virtual_editions` 选 `enabled` 时，基础 edition 必须至少有一个虚拟 edition，
否则抓包步骤报错。该镜像里 `COREN`、`CORECOUNTRYSPECIFIC` 与 `neutral` 下的 `APP`
都没有虚拟 edition，这几个要选 `disabled`。

CI 的 resolve 步骤会先向 `UUP dump` 校验 update id、语言与 edition 是否可用，
不通过就在抓包前停下。

## 产物

- 目录名与构建号由 CI 推导：该镜像得到 `Windows_11,_version_26H2_26300.10253_amd64`
- ISO 经 `scripts/verify-iso.ps1` 分层校验（L0–L8）后才打包
- 打包成与目录名同名的 7z 分卷（`-v1950M`），上传为 artifact，并发布为同名 release
- 构建记录写入 [versions.json](versions.json)，由 CI 提交回仓库

## 仓库原理和目的

- 运行时从 `UUP dump` 获取下载脚本，利用 `Github Actions` 自动生成 ISO 镜像
- `UUP dump` 脚本在远程运行，不耗时、不耗 CPU、不耗硬盘，坐等远程完成后下载即可
- 支持同时运行多个制作任务：同一个 update id 串行；不同 update id 并行，
  推出同一个目录名时按目录名串行
- `versions/` 不随仓库提交，由 CI 运行时抓取
