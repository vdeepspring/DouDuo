# 抖多多：编译规矩

- **编译只用 `scripts/build.sh`**，不要直接敲 `xcodebuild`，不要自己指定 `-derivedDataPath`，也不要用工具自带的编译按钮：
  - `scripts/build.sh sim [udid]`：模拟器 Debug，给了 udid 就顺便装进去
  - `scripts/build.sh sim-release [udid]`：模拟器 Release
  - `scripts/build.sh test <scheme> <udid> [-only-testing:…]`：跑测试
  - `scripts/build.sh ipa <输出目录> [提交]`：从干净的提交打未签名安装包（用户开口要才打）
- 编译目录固定在 `build/`，脚本带锁：别的对话在编时会自动排队，等着就行，不要为了不等而另建目录。
- **不要整份复制代码、`Vendor/` 或编译产物。** 要看旧版本用 `git show` / `git diff`；要编旧版本用 `ipa` 模式的 `[提交]` 参数。
- `build/dd` 里的 App 会被下一次编译覆盖。要对比改前改后，先把 `.app` 拷到任务文件夹，比完就提出来清。
- `Vendor/VLCKit` 的二进制不进 git，版本由 `scripts/fetch-vlckit.sh` 核对；它报版本不对时先查原因，别绕过。
