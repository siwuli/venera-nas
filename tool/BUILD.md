# Android ARM64 发行构建

本分支也可按 README 中的标准 Gradle 路径独立构建。为复用 1.6.3 已发布的原生插件，本次发行采用以下 Windows 流程。未复用上游签名。

1. 安装 Flutter 3.41.4，设置 FLUTTER_ROOT，运行 `flutter precache --android` 与 `flutter pub get`。使用 pubspec.lock 锁定的依赖。若改用本地源码目录，确保 Git 依赖与 resolved-ref 一致。
2. 运行 `./tool/aot.ps1`，从 lib/bootstrap_android.dart 注册 Android 插件并调用 lib/main.dart。脚本使用 SDK 自带的 frontend_server 和 android-arm64-release 的 gen_snapshot。
3. 从[上游 v1.6.3](https://github.com/venera-app/venera/releases/tag/v1.6.3) 取得 venera-1.6.3-arm64-v8a.apk，保存为 build/original.apk。脚本先校验官方文件的 SHA-256。
4. 发布前递增 pubspec.yaml 的版本和构建号。脚本同步写入版本名，ARM64 版本代码与 Gradle 一致，取构建号乘 10 再加 2。在 build 目录执行 `python ../tool/repack.py`，替换 libapp.so 和二进制清单中的应用 ID、派生权限、Provider 名称及标签，保留原生 MainActivity 类名。脚本会读取 FLUTTER_ROOT 下对应版本的完整 Material Icons 字体，确保新增图标可用。
5. 使用 Android Build Tools 34.0.0 和自己的密钥进行对齐、签名与验证。

```sh
zipalign -f 4 unsigned.apk aligned.apk
apksigner sign --ks /path/to/your-keystore --out venera-nas.apk aligned.apk
apksigner verify --verbose venera-nas.apk
```

不同签名不能直接覆盖安装。请将私钥和口令保存在仓库以外的安全位置。该流程仅适用于上游 v1.6.3 ARM64 和相同的原生依赖。修改原生插件、资源或 Kotlin 代码时请使用 Gradle 全量构建。
