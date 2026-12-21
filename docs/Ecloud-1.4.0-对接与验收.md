# Ecloud 1.4.0 对接与验收

工程和 Scheme 仍为 Glamo，最低 iOS 17。本地构建号为 2，Codemagic 归档继续使用流水线构建号。本次合并 1.1.0 至 1.4.0 的客户端需求，按要求排除整项 EC-201，沿用自动游客会话。没有新增登录、绑定邮箱、账号找回或赠送订阅。

## 客户端入口

| 需求 | 入口和行为 |
| --- | --- |
| EC-101 至 EC-104 | 包标识来自 `PRODUCT_BUNDLE_IDENTIFIER`。首启使用游客响应的 `shortLink`，后续处理 `ecloud`、`glamo` 两种 Scheme。相同短链可重复打开，多条链接逐条入栈。搜索提交和翻页沿用原始 `query`，包括首尾空格、大小写和加号。封面兼容多种字段、协议相对地址和站内根路径。 |
| EC-301 | 首页展示云盘最近保存的分组和观看历史。聚焦搜索框才显示搜索记录。续播遵循已有偏好，按当前游客和文件来源读取进度。 |
| EC-302、EC-303 | 分享页切换列表或卡片，每层默认全选。普通用户点内容打开 Plus 提示，勾选与保存可直接使用。保存前补齐分页并比较容量。通过服务端预估接口计算选中项，每批最多保存 100 项。提交后重读云盘核实，未完成时只重试剩余项。 |
| EC-304 | 免费用户云盘文件下载按 300,000 字节/秒控制写入。收藏离线任务在前台按系统报告的字节数调节。已验证 Plus 不加客户端限速。 |
| EC-305、EC-306 | 新安装用户可看两页引导或直接免费使用。老用户首次启动引导与保存前扩容提示分别按游客、设备本地自然日计次。普通用户实际保存成功后再展示 Plus 引导。每日临时空间仍按 04:00 UTC 重置。短链进入时优先展示分享页。 |
| EC-307、EC-308 | 播放页加载状态隐藏播放按钮，选项菜单使用裁切后的材质背景。搜索帮助与弹窗按内容高度布局，沿用七种语言。 |
| EC-401 | 文件 → 云盘 → 添加 → 上传到 Ecloud。系统文件选择器支持多选。确认上传时先核对整批容量和限制，再依次上传至根目录。本机导入保留原行为。 |
| EC-402 | 云盘项目 → 更多 → 创建分享链接。用户确认后请求服务端生成链接。仅在收到有效 HTTPS 地址后提供系统分享，禁止将资源直链当分享链接。 |
| EC-403 | 云盘和 Plus 分享预览可上下切换当前列表已加载的图片、视频、音频和 Quick Look 支持的文档。长文档在标题区上下滑动切换文件，正文区域保留滚动。只为当前项创建预览，离开文档时释放临时文件。 |

## 客户端接法

根据已确认的接口一致性，用 Stow 的请求和响应结构对照 Ecloud。以下相对路径均使用 `/app-api/ecloud/` 前缀。游客沿用 `/app-api/member/auth/app_tourist_login`，订单与购买确认沿用 `/app-api/flow/rights-order/`。不引用 Stow 域名、账号、商品或广告配置。

| 能力 | 请求与返回 |
| --- | --- |
| 配置与权益 | `release-package/getV2` 使用 `name=Ecloud`，`user/get` 携带当前 `userId`。搜索、分享资源与目录仍使用 Ecloud 的 `packageName`。 |
| 搜索与短链 | `search-check` 携带原文 `query` 和翻页游标。外部短链通过 `land-page/info_by_links` 读取详情，目录进入 `land-page/list_by_links_page`。子目录使用 `landingPage` 打开，转存优先使用 `flow_virtual_net_disk`。 |
| 预估与批量转存 | `POST resource/bind/preview` 逐个传 `externalLinks`，读取 `fileCount`、`selectedBytes`。同批短链去重，核对目标目录已有文件及子树大小。向 `POST resource/bind/batch` 提交 `externalLinks` 数组和 `parentId`，按响应节点、短链、类型、父级和大小核对。异常时重新读取目录，避免自动重发写请求。 |
| 上传 | `s3/multipart/init/presign/get` 传 `fileName`、`fileSize` 和 `md5`。秒传跳过分片和合并。普通上传通过 `s3/multipart/part/presign/get`、`s3/multipart/complete` 取得签名地址，合并后调用 `POST s3/tvm/complete` 核对对象键。签名请求和存储地址不附带游客令牌。 |
| 写入云盘 | 两种上传均调用 `POST net-disk/createFile`，传 `sessionId`、`url`（对象键）、`fileName`、`parentId=0`、`coverFile=false`。检查返回的 `ecloudId`、父级与文件大小。在同一上传面板重试时复用已确认的上传阶段。登记结果不确定时只刷新目录。 |
| 分享链接 | 普通用户通过 `advertisement/page?type=6` 分页读取分享记录，按记录 ID 去重，统计 `type=6`、`sourceType=5`、`status=1` 且未过期的链接。校验节点和子项锁定状态后，向 `POST resource/share` 提交 `ecloudIds` 数组和 `packageName`，直接读取 `data` 中的 HTTPS 字符串。 |

## 限制与待确认项

`getV2.quotaConfig` 的 `uploadBytesPerSecond`、`uploadMaxBytes`、`activeLinkLimit` 优先采用下发值。未下发时沿用 Stow 的上传与分享默认值，分别为每秒 37,500 字节、单文件 100,000,000 字节及同时有效 3 条。Ecloud 的免费下载速度仍按更版说明设置为每秒 300,000 字节。

- **上传地址**。预签名、上传确认及登记走 `GLAMO_UPLOAD_HOST`，目前默认使用 Ecloud 业务域名。若部署了独立上传域名，修改该配置即可。
- **文件类型**。Stow 未见免费用户文件类型白名单配置。Ecloud 暂保留 `uploadExtensions` 字符串数组，回退为 mp4、mov、m4v、jpg、jpeg、png、heic、pdf、txt。真实字段、格式与允许范围待确认。
- **空间提示**。Stow 在本机比较所选字节数与剩余容量，再按当日奖励记录区分次数用完和暂不可用。Ecloud 已采用该判断，并保留可选错误字段兼容。两种容量不足的实际后端业务码和响应示例尚未确认。

## 发布前核对

- **广告时机**。EC-305 的中断恢复保留同一游客的待展示标记。按 [AdMob 插页广告投放规则](https://support.google.com/admob/answer/6201362?hl=zh-Hans)，启动阶段只处理开屏广告和预加载。插页等待保存反馈结束或实际播放返回文件夹，并再次检查授权、会员、广告库存与 `displayInterval`。需真机验证被杀进程、冷启动、短链、跨天和购买后的互斥行为。
- **审核与隐私**。2026-12-21 对照 [Apple 审核指南](https://developer.apple.com/app-store/review/guidelines/) 2.5.19、5.6 复核本次差异。新增能力有应用内入口，未见本次增加审核专用分支、强制订阅或索评。上传与分享涉及用户内容，需对齐隐私政策、商店披露、内容治理和数据删除。套餐实际销售状态、权益兑现及恢复仍需核对正式配置与 Apple 沙盒。
- **待设备验证**。核对升级保留本机库、游客和续播进度，短链在多层预览时的承接，跨页选择与中断重试，低容量、无奖励、上传取消、分享限额、过期链接，以及横竖屏、Duo 折叠遮挡、大字号与 RTL。客户端无法保证系统后台下载、HLS 缓冲或并行传输的总带宽，严格限速需要服务端或 CDN 配合。
- **验证边界**。本次仅静态核对源码、配置、资源、本地化和差异。未编译、运行测试、启动应用或模拟器，未做真机和接口联调。
