# 相册清理 PhotoCleaner 1.0.0
基于开源 PhotoSwipe (github.com/noluyorAbi/photoswipe-ios, MIT, 见 LICENSE) 原代码编译。
仅改动: 手势方向改为左滑保留/右滑删除 (上滑收藏/下滑跳过不变)、底部按钮左右互换、卡片 KEEP/NOPE 印章与发光色镜像、App 名「相册清理」、图标、Bundle ID com.xiaozuo.photocleaner、相册权限文案中文。逻辑未重写。
功能: 全部/截图/最大文件优先/按年份/重复相似分组 (dHash+平均色+连拍)、撤销、进度记忆、待删队列持久化、复核后系统确认真删 (进最近删除30天)、释放空间估算、统计。本地识别不上传。
未签名 IPA, 全能签安装。逆向分析见 逆向分析说明.md。
