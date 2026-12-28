# 套壳工坊（ShellFrame）

给截图和录屏套上手机外壳的 iOS App，支持导入越狱设备用的套壳素材。
最低支持 iOS 17，iOS 27 可正常运行；只用系统公开接口，不需要越狱。

## 功能

- **截图套壳**：从相册或文件选截图，装进外壳，导出 PNG（可透明背景），保存到相册或分享
- **视频套壳**：选录屏视频，逐帧合成外壳，导出 MP4，保留原声和帧率
- **导入越狱套壳素材**：兼容 ShellX 等越狱插件的 `png + cfg` 成对素材
  - 多套素材打成一个 zip 压缩包，一次导入
  - 在文件选择器里多选成对的 png 和 cfg 导入
  - 只有 png 也行，自动识别透明屏幕挖孔
  - cfg 兼容 key=value / JSON / plist / 纯数字 / 归一化坐标等写法，尺寸写错自动修复
  - 素材库里可微调每套素材的屏幕区域，也可把素材导出回 png+cfg 的 zip
- **内置 3 套壳**：黑钛 / 白钛 / 原色钛，开箱可用
- 背景：透明 / 白 / 黑 / 自选颜色；画面可缩放、偏移微调

## 素材格式

一套素材 = 同名的两个文件，例如 `iPhone17ProMax.png` + `iPhone17ProMax.cfg`：

- **png**：外壳图，屏幕区域为透明挖孔
- **cfg**：记录屏幕区域在 png 里的像素坐标。推荐写法：

```
canvasWidth=1440
canvasHeight=3000
screenX=60
screenY=66
screenWidth=1320
screenHeight=2868
cornerRadius=170
```

`Samples/` 里有一套示例素材（zip 和散文件各一份），可以直接导入测试。

## 怎么得到 IPA

iOS App 只能在 macOS + Xcode 上编译，所以这里提供两种路子：

### 方法一：GitHub Actions 云端编译（不用 Mac）

1. 把本目录上传到你自己的 GitHub 仓库（免费账号即可）
2. 打开仓库的 **Actions** 页，运行 **Build unsigned IPA**
3. 跑完后在运行记录底部下载 `ShellFrame-unsigned-ipa`，里面就是未签名 IPA

### 方法二：有 Mac 时本地编译

```bash
brew install xcodegen
xcodegen generate
open ShellFrame.xcodeproj   # 在 Xcode 里选你的签名团队后 Run / Archive
```

## 怎么装到 iOS 27 手机上

未签名 IPA 不能直接安装，需要签名，任选其一：

- **AltStore / SideStore**：用自己的 Apple ID 签名，免费账号 7 天续签一次
- **证书签名工具**：用你买的个人/企业证书签名后安装
- 付费开发者账号：Xcode 里直接 Archive 导出

注意：iOS 27 没有越狱和巨魔（TrollStore），所以只能走上面的签名路线。

## 工程结构

```
ShellFrame/
  ShellFrameApp.swift   入口
  ContentView.swift     界面（套壳 / 素材库 / 说明）
  MaterialStore.swift   素材导入、持久化、内置壳、挖孔识别
  CFGParser.swift       cfg 兼容解析
  ZipReader.swift       zip 读写（无第三方依赖）
  Compositor.swift      截图 / 视频合成导出
project.yml             XcodeGen 工程定义
.github/workflows/      云端编译未签名 IPA
Samples/                示例素材
```
