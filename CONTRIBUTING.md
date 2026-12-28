# 参与指南

欢迎提问题、提想法、改代码。

## 提问题

到 [Issues](https://github.com/s840207702/feijian/issues/new/choose) 选一个模板。写清楚系统、软件版本、用的哪个功能、拖了什么文件，最好带一张截图，能快很多。截图和文件发之前看一眼，别带上私人信息。

## 改代码

改动大的先开 Issue 说一声，免得做完发现方向不合适。非剪只做剪辑以外的活，不做时间线剪辑，也尽量少用大模型。

1. 按 [README](README.md#自己编译) 把软件跑起来。
2. 从 `main` 拉一个分支改。
3. 提交前跑一遍：

   ```bash
   flutter analyze
   ```

   ```bash
   (cd app && flutter test)
   ```

   ```bash
   for p in core engine online; do (cd packages/$p && dart test) || break; done
   ```

4. 提 Pull Request，说说改了什么、为什么改、在哪种系统上试过。改了界面的带上前后截图。

几条约定：

- 代码用 `dart format -l 120` 排版；注释、界面文字都用中文，说人话。
- 参数怎么变成 FFmpeg 命令、文件怎么起名，放 `packages/core`，写成不碰文件系统的函数，带上测试。
- 不动用户的原文件，成品另存一份。
- Mac 和 Windows 都要能用；只在一边试过的，在 Pull Request 里写明。
- 引入新的第三方代码或模型，许可证要允许随 MIT 项目一起分发（GPL、AGPL 的代码不要合进来），并写进[第三方软件说明](third_party/第三方软件说明.md)。

这个仓库每发一版同步一次，`main` 上一版一个提交。你的改动我会先合到开发用的仓库里试过，再随下一版放出来。

提交的代码按 [MIT](LICENSE) 授权。
