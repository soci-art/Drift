📢 **Drift 预发行 3.5.10 更新公告**

本版重点：
- 本机壁纸管理新增导出功能：勾选已刷入的壁纸后可导出为 `.tendies` 文件，保存到「文件」App 的 `Drift/Exports` 文件夹，可直接重新导入 Drift 再刷入。
- 导出会原样打包整个描述符目录，视频、CAML、贴图、缩略图和 plist 等动画素材一并保留；Collections、Photos、Mercury 的类型会写入 `drift-export.json`，重新导入时自动识别。
- 导出复用当前可用商店通道，`configurations` 和 `descriptors` 里的条目都能导出。
- 本机壁纸管理读取与删除统一尝试所有可用通道：本机直刷 / Hotd0g直刷失败后自动回落内核直刷；带原始回执的删除也不再固定原通道，直到所有通道都未成功才报错。

构建 1。
