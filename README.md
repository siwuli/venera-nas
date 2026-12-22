# Venera NAS

安装 APK 后可以在手机上下载和阅读漫画。已有 Komga 账号时，打开底部「漫画库 → 连接漫画库」，填写 Komga 地址、邮箱和密码，点「验证并保存」。无需部署接收服务，也无需 WebDAV 或图源。可以直接浏览书库、搜索、看封面、阅读和同步进度。

[下载 ARM64 安装包](https://github.com/siwuli/venera-nas/releases/latest) · [接收服务](bridge/) · [原版说明](UPSTREAM.md) · [GPLv3](LICENSE)

这是基于 [Venera 1.6.3](https://github.com/venera-app/venera/tree/a0eba914f4c2a84ac1bc925adec2baabe920b9be) 的独立分支。Android 包名为 `com.github.wgh136.vennas`，可与原版共存。安装包没有预置用户、图源、漫画、下载地址或密钥。请仅下载有权保存的内容。

## 选择适合自己的用法

| 想做什么 | 在应用中怎么选 | 需要什么 |
|---|---|---|
| 从图源下载到手机，离线阅读 | 默认使用手机本地 | 自行添加有权使用的图源 |
| 阅读已有 Komga 书库 | 连接方式选 Komga | 服务根地址、邮箱和密码，也可用 API Key |
| 浏览 WebDAV 文件夹，下载或上传 CBZ | 连接方式选 WebDAV | WebDAV 根目录 URL、用户名和密码 |
| 阅读 Komga，同时将图源漫画写入书库 | 在 Komga 连接中开启「通过 WebDAV 写入书库」 | 对应书库的可写 WebDAV 地址和凭据 |
| 让服务器代为下载部分图片 | 选择「接收服务」 | 可选的 Venera Bridge 地址和令牌 |

### 直连 Komga

* 例如网页地址是 `https://example.org/komga/#/dashboard`，服务地址填 `https://example.org/komga`。使用已有的 [Komga 账号或 API Key](https://komga.org/docs/openapi/komga-api/)。权限由该账号决定。可先点「测试连接」查看能访问的库。
* 「漫画库」可以切换本机和远程，点系列看章节，点章节或「继续阅读」打开阅读器。联网翻页会向 Komga 写回进度。首次连接时不会为特定图源在后台遍历整个 Komga 书库。
* 仅连接 Komga 时，图源下载保存在手机。[Komga 导入接口](https://komga.org/docs/openapi/import-books/)接收服务器能访问的文件路径。要从手机写入新 CBZ，可选已有的 WebDAV 写入目录，完成后应用会请求[扫描该库](https://komga.org/docs/openapi/library-scan/)。只阅读无需开启这项功能。

### 下载和阅读

1. 「漫画库」右上角或「设置 → 应用 → 默认下载位置」可选择手机和已连接的可写目标。可写连接默认下载到远端。已使用 Bridge 的用户会沿用原有配置。切换连接前先完成或取消队列任务。
2. 图源详情页可选章节、补齐缺章，也支持从本地收藏批量下载。点「全选」勾选所有未下载章节，留在当前页逐一排除不需要的章节，点「下载选中」才继续。已下载章节保持锁定。远程下载可选库、子目录和系列文件夹。每章生成一个含 ComicInfo.xml 的 CBZ。本地下载使用原生图片目录，完成后在「手机本地」阅读。
3. 单独使用 WebDAV 时可浏览文件夹。首次打开 CBZ 会下载并导入手机，之后从本地打开。若远端替换了同名文件，请删除对应本地副本后重新打开。单个导入文件和解压图片总量各限 1 GiB，最多 5000 页，每页最多 48 MiB。
4. 下载队列支持暂停、恢复和取消。应用被系统回收后，重开队列点开始。连接页可以断开连接并清除本机保存的连接凭据、默认远程目录和最近入库列表，漫画文件会保留。

### 恢复下载与图源额度

有些图源在请求一章的图片列表时就会扣整章额度。应用先核对已有章节，再向图源申请图片。手机本地按章获取列表，WebDAV 按文件和章节指纹检查，Bridge 任务保存已完成的章节。模拟测试中，49 章已完成 36 章时只请求余下 13 章，全部完成后恢复不再申请。

手机可单独升级。旧版 Bridge 通过本机任务记录和可查到的 Komga 文件名核对。旧队列没有完成记录、文件尚未扫描或一章只传了一部分时，仍可能重新申请该章。可选的新版 Bridge 支持批量检查实际归档和进行中的任务，不依赖 Komga 是否已扫描。它还可以直接归档已经收齐的页面。稳定的章节标识和相同的目标目录是识别已有文件的前提。

## 可选的接收服务

### 下载线程数

从 NAS 8 起，使用「设置 → 网络 → 下载线程数」调节每章同时请求的图片数，范围 1–16，沿用已有数值，新安装默认 5。适用于本地图片下载、手机中转和新版 Bridge 直下。WebDAV 仍按顺序写入 CBZ。这项设置不会增加同时申请图片票据的章节数。

* 新版 App 在提交和跟踪直下任务时发送当前设置。调节后，正在传输的页面会继续下载，下一次补充请求时按新上限执行。服务器任务页显示当前并发数、有效上限和正在下载的页码。图源超时或返回 HTTP 429 时建议调低并发。
* 新版 Bridge 兼容旧 App。没有收到线程设置时默认同章 4 页并发。旧 Bridge 仍然单页直下。要从手机控制服务器并发，请同时升级 App 和 Bridge。
* 可选的 `max_download_threads` 用于在 Bridge 的 `komga.json` 中限制所有直下任务共用的线程池大小，取值为 1–16 的整数，默认 16。每章的有效上限取服务器上限与手机设置的较小值。多个任务会共享线程池。图片按原始页码保存，失败时保留已成功传输的页面。

### 查看服务器进度和控制手机流量

NAS 7 的图片票据直下、服务器任务列表和详细错误需要更新 App 和 Bridge。原来的手机本地下载、Komga、WebDAV 均不依赖 Bridge。旧版接收服务仍能处理普通请求，缺少新功能时手机会给出提示。

* 在「连接漫画库 → 接收服务 → 正文下载方式」选择策略。默认「优先服务器，手机中转前询问」会暂停并显示原因。可在下载队列点「手机中转本章」，本次确认只允许当前章使用手机传图。另可选择「仅服务器下载」或「允许自动手机中转」。仅服务器模式下手机仍负责解析图源、获取图片票据、发送封面和查询进度。
* 打开「下载队列」即可查看当前章、章节序号、已保存页数和总页数。右上角「服务器任务」每 2 秒查询一次，显示排队、直下、中转、暂停、失败和入库等状态，以及已保存的图片大小和最近进展时间。服务器任务列表独立于手机队列，显示最多 100 项，包含服务本次启动后最近完成的 20 章。这里的入库指 CBZ 已写到目录，Komga 扫描可能稍晚完成。
* 直下出错时，先看失败页和错误原因。HTTP 403 可能涉及票据过期或图源对网络的限制，429 表示请求受限。普通「重试」会优先复用当前应用进程内的章节图片地址。只有需要换新地址时才点「重新申请图片」，该操作可能产生新额度消耗。应用重启后，尚未完成的章节也可能需要新票据。
* 为避免提前申请后续章节票据，手机按章提交，每次提交后立即跟踪该章。退出 App 不影响服务器上已提交的直下任务。后续尚未提交的章节需手机继续运行。服务器重启后会尝试恢复已提交任务。
* 支持通过 HTTPS 向可信 Bridge 传递临时 `X-Image-Ticket`，图片本身也必须是 HTTPS。跨主机跳转会移除该请求头。不会把图源的 Cookie、Authorization 或脚本发送给 Bridge。如果图源把票据绑定到手机 IP，服务器可能仍无法使用，请查看失败原因。
* 使用反向代理时，保持原有接口可用，并允许已认证的 `POST /status/tasks`、`POST /status/chapters` 和 `POST /status/<任务编号>`。进度响应只包含任务元数据，不包含图片 URL、票据或请求头。令牌持有人可查看同一接收服务的任务，请勿共享。

### 升级接收服务

已部署 Bridge 的用户如需服务端批量核对，可在 bridge 目录运行 `docker compose up -d --build`，保留配置、队列和书库挂载。Bridge 会在队列目录保存 `.server-id`，同一实例更换地址时保留默认目录和最近入库记录。不同实例请使用独立队列目录。直连 Komga 通过库 ID 集合及 WebDAV 根地址识别书库。

Bridge 支持按 JM 编号查询。目录和章节按原始编号匹配，只有第 5 话时不会把它当作第 1 话。直连 Komga 搜索编号时也可按需分页查找。

## 远程下载的命名和封面

* `jm` 图源的系列文件夹按 `JM编号-标题` 命名，章节按 `01.cbz`、`02.cbz`…… 保存，与已有的 JM 漫画库格式一致。
* 其他图源的章节保存为 `00001 章节名 [指纹].cbz`；重复下载到同一位置时会识别指纹并跳过已存在的章节。
* 下载时会把图源封面写入系列目录（`cover.jpg`、`cover.png` 或 `cover.webp`）；取不到图源封面时使用正文第一页。目录中已有 `cover.*` 或 `poster.*` 时不会覆盖。Komga 库开启 `importLocalArtwork`（导入本地封面）后，扫描即可使用该文件作为系列封面。

## WebDAV 目录映射

例如 Komga 的书库指向服务器目录 `/data/Comics`。如果 WebDAV URL 已指向 Comics 目录，库的相对目录留空。如果 URL 指向它的父目录，填写 `Comics`。再填写子目录「科幻」、系列文件夹「示例书」，最终文件将写到 `Comics/科幻/示例书/`。每个库独立记住其 WebDAV 映射。

* 支持带子路径的服务 URL。请填写最终地址，客户端不会携带凭据跟随重定向。优先用 HTTPS。仅在可信网络中考虑明文 HTTP。
* WebDAV 浏览需要 Basic 认证、PROPFIND 和 GET，上传还需要 MKCOL、HEAD、分块 PUT、MOVE 和 DELETE。测试连接会检查根目录读取权限，首次上传才能验证写权限。失败时尽量删除临时 .part 文件。重试会重新传输未完成的章节。单个 ZIP32 文件须小于 4 GiB。
* Komga 账号需要读取库的权限。即时扫描通常需要管理员权限，无法触发时请在 Komga 手动扫描或等待定时扫描。检查 WebDAV 写入路径和 Komga 扫描路径是否一致。
* 服务器凭据保存在应用私有文件内，不进入 Venera 自带的导出或 WebDAV 备份。下载用 WebDAV 和原版「数据同步」是两套设置。

### 升级和数据备份

* 升级前建议手动导出应用数据。首次打开会按图源和漫画编号迁移现有历史记录。旧版未按服务器区分的图片需要联网重新缓存。损坏的设置文件会保留在应用目录，文件名带有 `.corrupt-` 和时间戳。
* 「数据同步」只管理 `天数-版本号.venera` 格式的备份。上传成功并保存本地版本后再清理旧文件，正常保留最多 10 份。远端版本较新时会暂停自动上传，请根据需要选择下载或手动上传。手动上传会保留尚未下载的最新远端版本。
* 自动生成的同步包排除 WebDAV 登录信息。手动导出用于迁移，可能含账号和 Cookie。请妥善保管备份。

## 运行接收服务

服务使用 Python 3.12 和 requests。以下示例使用 Docker Compose。将代码仓库的 bridge 目录作为工作目录。

```sh
cd bridge
umask 077
mkdir -p config state media/Comics media/Serial
cp komga.example.json config/komga.json
openssl rand -hex 32 > config/token
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 365 \
  -subj '/CN=venera-bridge' -keyout config/tls.key -out config/tls.pem
openssl x509 -in config/tls.pem -noout -fingerprint -sha256
```

* 在 compose.yaml 中把 `./media:/media` 左边改成书库共同父目录。也可以把各库分别挂载到 `/media/Comics` 和 `/media/Serial`。准备好的目录必须允许容器用户读写，并支持同目录硬链接。
* 编辑 config/komga.json。roots 的键要对应 /media 下的真实一级目录，name 是手机显示的库名。需要自动扫描时填写服务容器可访问的 komga_url、api_key 和每个库的 id。不配置时仍可生成 CBZ。示例中的 komga 主机名需要在同一 Docker 网络中才能解析。
* 在 bridge/.env 中填 LAN_IP、PUID、PGID，每行一个键值对。LAN_IP 是宿主机的局域网 IP，默认只发布到回环地址。容器用户默认 UID/GID 为 1000，确保它能读取 config 并写入 state 和漫画目录。配置文件仅限服务用户读取。
* 执行 `docker compose up -d --build`。在手机端选择「接收服务」，URL 填 `https://你的局域网地址:8092`，令牌填 config/token 内容，自签名指纹填上面命令输出的十六进制值。证书更换后要更新指纹。使用受信任证书时可不填。
* 不用容器时，在独立工作目录放置 komga.json、token、tls.key、tls.pem，设置 media、stage、bind 和 port，使用非特权账户运行 `python3 /path/to/server.py`。限制服务仅在可信内网或 VPN 可达。不要把工作目录放进书库或静态文件服务。

### 下载行为和边界

接收服务为单用户设计，持有令牌即可向已配置的目录写入。请勿公开令牌或直接对公网开放端口。未完成的任务可能暂存带签名的图片 URL 和临时图片票据，队列目录应只允许服务账号访问。

手机负责解析图源和提交章节。可直接获取的图片交给服务器后台下载，服务会尝试恢复重启前的任务。直下限公网 IPv4 的 HTTP/HTTPS 标准端口，无法直下、需要脚本处理或特定认证时，按所选策略暂停或使用手机中转。将 direct 设为 false 可关闭服务器直下。中转需要保持应用运行，图片在内存中逐页传输。WebDAV 模式始终需要手机在线。普通在线阅读仍使用原版缓存；下载时会另外上传图源封面。

接收服务限制每页 48 MiB，每章最多 5000 页，临时卷至少保留 2 GiB。已暂停的临时数据约 7 天后清理。移动网络切换、图源过期、风控和系统后台限制都可能影响下载。无法联系服务器时，取消操作不保证终止已提交的任务。

## 构建和测试

使用 Flutter 3.41.4、JDK 17、Android SDK、NDK 28.0.13004108 和上游项目要求的 Rust 工具链。运行 `flutter pub get` 和 `flutter build apk --debug`。发行构建在 android/key.properties 中设置 storeFile、storePassword、keyAlias 和 keyPassword 后运行 `flutter build apk --release`，请使用自己的签名。常规 Flutter 构建的入口是 lib/main.dart。

本次 ARM64 发行包沿用上游同版本的 Android 原生库和资源，重新编译 Dart AOT 和签名。详见 [发行构建说明](tool/BUILD.md)。仅 Android ARM64 做过真机验证。其他平台没有验证。

在项目根目录运行以下命令。独立 Dart 测试需要系统 SQLite，Windows 使用系统自带的 `winsqlite3.dll`。接收服务测试使用 Python 3.12，请在虚拟环境中安装与 `bridge/Dockerfile` 相同的 `requests>=2.32.4,<3`。

```sh
set -e
dart analyze lib test tool
flutter test
for script in test/*.dart; do
  case "$script" in
    *_test.dart) continue ;;
  esac
  dart "$script"
done
dart --enable-asserts tool/nas_smoke.dart /tmp/venera-smoke.cbz
python3 -m unittest discover -s bridge -v
```

`flutter test` 验证队列关闭和并发读写。独立 Dart 测试覆盖历史记录迁移、备份恢复、稀疏章节、续读、图片大小、缓存隔离、分页和 WebDAV 上传。冒烟测试通过回环服务器模拟 Komga 和 WebDAV，生成可检查的 CBZ。Python 测试使用临时目录检查路径限制、取消、续传、归档及大型书库索引。测试不会访问真实书库。

## 许可

保留上游版权声明和 GPLv3 许可。2026-12-17 起本分支修改了 Android 应用标识、下载队列、首页、服务器设置和同步行为，添加了 WebDAV 流式写入、可选的接收服务，以及在应用内浏览 Komga 漫画库、使用 Venera 阅读器阅读并同步阅读进度的功能。上游维护者与本分支的发行、签名和服务无关。
