# Venera NAS

在 Android 上选漫画和章节，保存到自己的漫画库。底部「漫画库」可直接浏览 Komga、搜索编号、查看封面与章节、打开下载队列。用 Venera 阅读器阅读时会同步 Komga 进度。支持详情页下载、补齐缺章和本地收藏批量下载。

[下载 ARM64 安装包](https://github.com/siwuli/venera-nas/releases/latest) · [接收服务](bridge/) · [原版说明](UPSTREAM.md) · [GPLv3](LICENSE)

这是基于 [Venera 1.6.3](https://github.com/venera-app/venera/tree/a0eba914f4c2a84ac1bc925adec2baabe920b9be) 的独立分支。Android 包名为 `com.github.wgh136.vennas`，可与原版共存。安装包没有预置用户、图源、漫画、下载地址或密钥。请仅下载有权保存的内容。

## 连接方式

| 方式 | 需要填写 | 适合的情况 |
|---|---|---|
| 接收服务 | Bridge URL、令牌，自签名证书另填 SHA-256 指纹 | NAS 可以运行一个小服务，希望尽量由服务器下载 |
| Komga + WebDAV | Komga URL、API Key、WebDAV 根目录 URL、用户名和密码 | 已有可写 WebDAV，不想部署 Bridge |

[Komga 的导入功能](https://komga.org/docs/guides/import-books/)处理服务器上已有的书籍。Komga 模式会直接查询其[漫画库列表](https://komga.org/docs/openapi/get-libraries/)，使用 WebDAV 写入文件，再请求[扫描该库](https://komga.org/docs/openapi/library-scan/)。仅有 Komga URL 和 API Key 无法上传书籍。两种连接方式都支持在应用内打开漫画库：接收服务会代理需要的 Komga 查询、封面、页面和阅读进度接口，Komga 模式则直接访问 Komga。

## 手机操作

1. 如要迁移，先在原版「设置 → 应用」导出应用数据，在新应用导入。保留原版直到核对结束。导出文件可能包含 Cookie 和账号配置，请妥善保管。本地漫画文件需单独处理。
2. 点击底部最右侧的书本图标进入「漫画库」。首次使用点「打开服务器设置」，已有连接时点搜索栏右侧的调节图标。填写地址，点「测试连接」确认库列表，再点「验证并保存」。队列有任务时不可切换服务器。
3. 漫画库右上角的文件夹图标可设默认下载位置。漫画详情点「下载到服务器」，选择章节、库、可选子目录和系列文件夹。批量任务按书名分文件夹。应用会记住上次选择的库及子目录。
4. 漫画库右上角下载图标打开队列。可暂停、重试或取消任务。队列空闲时显示最近 12 本入库记录。应用被系统回收后，重开队列点开始以恢复。
5. 每章生成一个带 ComicInfo.xml 的 CBZ。重复提交到相同位置会跳过已存在的同一文件。已有文件不被覆盖。无分章的作品作为单章处理。该分支的下载按钮走按页下载，不使用原版的整包下载选项。
6. 点击底部「漫画库」切换库、搜索和刷新，列表下滑加载更多。也可在设置中将其选作启动页。点开系列可查看封面、简介、章节和进度。点章节或「继续阅读」会用 Venera 阅读器打开服务器上的 CBZ。翻页后进度会自动写回 Komga。
7. 图源详情页显示「已入库」「未下载」或「有新章节」。点「补齐」会重新查询服务器，按原始编号筛出缺章。可核实目录时直接加入队列，缺少目录信息时需选择保存位置。也可以点「选章节和目录」手动指定。JM 系列通过标准目录名自动关联，其他图源可用本机新版下载后记录的目录查找。只有第 5 话时，第 1 话仍从图源读取，续读记录保留第 5 话。
8. 同一本 JM 漫画的在线阅读、服务器下载阅读和漫画库阅读共用一条历史记录，不会再出现「两本」记录；历史页可点回原图源详情页，离线时也会在错误页提供直接读取漫画库的入口。打开过的系列会缓存元数据，看过的页面会进入普通缓存；离线且页面未缓存时会提示重试。

## 更新接收服务

升级到 NAS 4 请同时更新手机和 Bridge。Docker 用户可在 bridge 目录运行 `docker compose up -d --build`。保留配置、队列和书库挂载。Bridge 首次启动会在队列目录生成 `.server-id`。同一实例从内网切换至公网时可据此保留默认目录和最近入库记录。不同服务器请使用独立的队列目录。旧版首次升级可在原地址连接成功后再更换地址。直连 Komga 模式通过库 ID 集合及 WebDAV 根地址识别。

Bridge 为每个库分页建立 JM 编号索引。可搜索纯数字或带 JM 的完整编号。首次请求会加载索引，扫描后缓存失效，外部变动最多缓存约两分钟。直连 Komga 或旧版 Bridge 在标题搜索没有结果时会分页检查文件夹名。大型库建议使用新版 Bridge。

升级此版本后，已缓存的漫画库图片需要联网重新加载一次。封面和正文缓存按服务器标识分开，同一 Bridge 更换访问地址可继续使用新缓存。历史库升级会在事务中保留旧记录，按图源与漫画 ID 一起区分同编号作品。升级前建议先导出备份。

## 命名和封面

* `jm` 图源的系列文件夹按 `JM编号-标题` 命名，章节按 `01.cbz`、`02.cbz`…… 保存，与已有的 JM 漫画库格式一致。
* 其他图源的章节保存为 `00001 章节名 [指纹].cbz`；重复下载到同一位置时会识别指纹并跳过已存在的章节。
* 下载时会把图源封面写入系列目录（`cover.jpg`、`cover.png` 或 `cover.webp`）；取不到图源封面时使用正文第一页。目录中已有 `cover.*` 或 `poster.*` 时不会覆盖。Komga 库开启 `importLocalArtwork`（导入本地封面）后，扫描即可使用该文件作为系列封面。

## WebDAV 目录映射

例如 Komga 的书库指向服务器目录 `/data/Comics`。如果 WebDAV URL 已指向 Comics 目录，库的相对目录留空。如果 URL 指向它的父目录，填写 `Comics`。再填写子目录「科幻」、系列文件夹「示例书」，最终文件将写到 `Comics/科幻/示例书/`。每个库独立记住其 WebDAV 映射。

* 支持带子路径的服务 URL。请填写最终地址，客户端不会携带凭据跟随重定向。优先用 HTTPS。仅在可信网络中考虑明文 HTTP。
* WebDAV 必须支持 Basic 认证、PROPFIND、MKCOL、HEAD、分块 PUT、MOVE 和 DELETE。测试连接会检查根目录读取权限，首次上传才能验证写权限。失败时尽量删除临时 .part 文件。重试会重新传输未完成的章节。单个 ZIP32 文件须小于 4 GiB。
* API Key 需要读取库的权限。即时扫描通常需要管理员权限，无法触发时请在 Komga 手动扫描或等待定时扫描。检查 WebDAV 写入路径和 Komga 扫描路径是否一致。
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

接收服务为单用户设计，持有令牌即可向已配置的目录写入。请勿公开令牌或直接对公网开放端口。未完成的任务可能暂存带签名的图片 URL，队列目录应只允许服务账号访问。

手机负责解析图源和提交章节。可直接获取的图片交给服务器后台下载，服务会尝试恢复重启前的任务。直下限公网 IPv4 的 HTTP/HTTPS 标准端口，无法直下、需要脚本处理或特定认证时使用手机中转。将 direct 设为 false 可关闭服务器直下。中转需要保持应用运行，图片在内存中逐页传输。WebDAV 模式始终需要手机在线。普通在线阅读仍使用原版缓存；下载时会另外上传图源封面。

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
