# VPS 运维脚本与 Telegram 机器人集合

本仓库收录用于 Linux VPS 的独立运维 Shell 脚本及 Telegram 管理机器人，涵盖媒体处理与推流、直播录制控制、节点日志审计和系统日常维护。各子项目相互独立，部署前请进入对应目录阅读说明并核对服务器路径、凭据和权限配置。

---

## 目录结构与项目导航

### 1. Telegram 机器人（`vps-telegram-bot/`）

| 项目 | 实现 | 核心功能 | 文档与配置 |
| --- | --- | --- | --- |
| [`media-control-bot`](vps-telegram-bot/media-control-bot/) | Rust | 媒体目录浏览、无损合并与转封装、RTMP 推流、YouTube 续传上传、回收站与磁盘告警 | [README](vps-telegram-bot/media-control-bot/README.md) · [使用指南](vps-telegram-bot/media-control-bot/使用指南.md) · [架构](vps-telegram-bot/media-control-bot/ARCHITECTURE.md) · [`.env.example`](vps-telegram-bot/media-control-bot/.env.example) |
| [`bilive_bot`](vps-telegram-bot/bilive_bot/) | Rust / Python | 对接 Bililive-go `/api`，管理直播监控与录制任务；Rust 版支持任务详情、写入速度估算与流信息分页 | [总览](vps-telegram-bot/bilive_bot/README.md) · [Rust 版说明](vps-telegram-bot/bilive_bot/RUST/README.md) · [`.env.example`](vps-telegram-bot/bilive_bot/RUST/.env.example) |
| [`xboard_audit_bot`](vps-telegram-bot/xboard_audit_bot/) | Rust / Python | 汇总 `xboard-node` 连接审计日志并推送至 Telegram；Rust 版支持多台 VPS 通过 rsyslog TLS 集中上报 | [总览](vps-telegram-bot/xboard_audit_bot/README.md) · [Rust 版说明](vps-telegram-bot/xboard_audit_bot/RUST版本/README.md) · [使用向导](vps-telegram-bot/xboard_audit_bot/使用向导.md) · [多机日志](vps-telegram-bot/xboard_audit_bot/多台vps日志推送.md) |
| [`vpsupload_bot`](vps-telegram-bot/vpsupload_bot/) | Python（含早期 Rust 版） | 早期媒体管理与上传机器人，提供 `install_bot.sh` 与 systemd 服务模板 | [README](vps-telegram-bot/vpsupload_bot/README.md) |

### 2. 常用 VPS Shell 脚本（[`常用VPS .sh文件/`](常用VPS%20.sh文件/)）

完整脚本列表与参数说明见 [脚本说明](常用VPS%20.sh文件/说明.md)。

- **`system/` 系统维护**：
  - [`sshkey_manager.sh`](常用VPS%20.sh文件/system/sshkey_manager.sh)：交互式管理 SSH 公钥（含 FIDO2 硬件密钥）、密码登录开关与端口迁移，具备配置事务备份、自动回滚及防火墙/SELinux 放行能力。
  - [`linuxcheck.sh`](常用VPS%20.sh文件/system/linuxcheck.sh)、[`lscolorsetup.sh`](常用VPS%20.sh文件/system/lscolorsetup.sh)、[`monitor_xrayr.sh`](常用VPS%20.sh文件/system/monitor_xrayr.sh)：系统状态排查、终端配色配置与 XrayR 日志告警。
- **`media/` 媒体处理**：
  - [`viedo_master.sh`](常用VPS%20.sh文件/media/viedo_master.sh)、[`convert_flv_copy_mp4.sh`](常用VPS%20.sh文件/media/convert_flv_copy_mp4.sh)、[`convert_flv_to_mp4.sh`](常用VPS%20.sh文件/media/convert_flv_to_mp4.sh)、[`stream_videos_with_interval.sh`](常用VPS%20.sh文件/media/stream_videos_with_interval.sh)、[`download_video.sh`](常用VPS%20.sh文件/media/download_video.sh)、[`delete_old_files.sh`](常用VPS%20.sh文件/media/delete_old_files.sh)。
- **`network/` 网络与转发**：
  - [`tdl_commands.sh`](常用VPS%20.sh文件/network/tdl_commands.sh)、[`tdl_forward_commands.sh`](常用VPS%20.sh文件/network/tdl_forward_commands.sh)、[`v2bx/install.sh`](常用VPS%20.sh文件/network/v2bx/install.sh)。

---

## 选型与使用建议

- **媒体管理 / 推流 / YouTube 上传**：优先使用 [`media-control-bot`](vps-telegram-bot/media-control-bot/)（需 Linux 环境及 `ffmpeg`、`ffprobe`）；若沿用旧版 Python 环境再查看 [`vpsupload_bot`](vps-telegram-bot/vpsupload_bot/)。
- **Bililive-go 直播录制控制**：优先使用 [`bilive_bot/RUST`](vps-telegram-bot/bilive_bot/RUST/)，通过 `.env` 配置，可直接使用 Actions 编译产物部署。
- **Xboard 节点审计**：优先使用 [`xboard_audit_bot/RUST版本`](vps-telegram-bot/xboard_audit_bot/RUST版本/) 搭配 [`xboard_audit_manage.sh`](vps-telegram-bot/xboard_audit_bot/xboard_audit_manage.sh)，主机运行审计程序，其余节点通过 rsyslog TLS 转发日志。

---

## GitHub Actions 云端构建

仓库为三个 Rust 机器人配置了独立的 `x86_64-unknown-linux-musl` 静态编译工作流，构建产物上传为 GitHub Actions Artifact（不自动创建 Release）：

| 工作流 | 对应项目 | 触发方式 | 产物名称与内容 |
| --- | --- | --- | --- |
| [`build.yml`](.github/workflows/build.yml) | `media-control-bot` | `main`/`master` 推送或 PR（对应目录变更） | `media-control-bot-linux-x86_64`（静态二进制） |
| [`bilive-bot.yml`](.github/workflows/bilive-bot.yml) | `bilive_bot/RUST` | `main`/`master` 推送、PR 或手动触发 | `bilive-bot-linux-x86_64-musl`（单元测试 + 静态二进制 + `.sha256` + `Cargo.lock`） |
| [`xboard-audit.yml`](.github/workflows/xboard-audit.yml) | `xboard_audit_bot/RUST版本` | `main`/`master` 推送、PR 或手动触发 | `xboard-audit-linux-x86_64-musl`（单元测试 + 静态二进制 + `.sha256` + `Cargo.lock`） |

---

## 安全与运行须知

- **敏感凭据**：Telegram Bot Token、YouTube OAuth 凭据、RTMP 推流地址及节点 TLS 私钥仅应保存在目标服务器（如 `.env` 或 `/etc/xboard-audit/`），切勿提交到仓库。
- **高危操作确认**：
  - 修改 SSH 端口或关闭密码登录（`sshkey_manager.sh`）前，请保持当前 SSH 会话在线并先在云安全组放行新端口。
  - [`delete_old_files.sh`](常用VPS%20.sh文件/media/delete_old_files.sh) 会直接删除匹配文件，使用前务必先核对 `TARGET_DIRS` 和 `KEYWORDS`。
  - [`bilive_bot/deploy.sh`](vps-telegram-bot/bilive_bot/deploy.sh) 与 [`xboard_audit_manage.sh`](vps-telegram-bot/xboard_audit_bot/xboard_audit_manage.sh) 会修改 systemd、rsyslog 或目录内容，执行前请先阅读脚本源码并备份关键配置。

---

## 许可证

本项目基于 [MIT License](LICENSE) 开源。
