# 生图、相册与表情包

核对基线：2026-11-17 / +439。状态为源码入口核对，不等同真机通过。[目录](INDEX.md) · [更新规则](CHANGE_GUIDE.md)

## 入口与职责

| 入口 | 用途 |
| --- | --- |
| [illustration_client.dart](../../lib/core/illustration/illustration_client.dart) | 生图请求 |
| [illustration_prompt.dart](../../lib/core/illustration/illustration_prompt.dart) | 提示词与预设 |
| [safe_public_image_downloader.dart](../../lib/core/media/safe_public_image_downloader.dart) | 外部图片下载 |
| [assistant_image_attachment_service.dart](../../lib/core/media/assistant_image_attachment_service.dart) | 助手图片附件 |
| [sticker_pack_storage.dart](../../lib/core/stickers/sticker_pack_storage.dart) | 表情包资源 |
| [message_attachment_storage.dart](../../lib/core/storage/message_attachment_storage.dart) | 聊天附件存储 |

## 状态与边界

生成成功、文件入库、消息挂图、相册收藏和分享回执是不同环节。图片文字描述不能冒充实际识图；QQ 与 App 来源/开关要分别核对。删除表情包或文件不应破坏备份引用一致性。

## 小改动如何落点

改预设时保持各画风独立；改下载/存储时检查来源限制、大小、引用计数与存档。改识图按钮只动布局也要覆盖窄屏和长文案。

## 回归入口

- [illustration_flow_test.dart](../../test/illustration_flow_test.dart)
- [image_vision_test.dart](../../test/image_vision_test.dart)
- [companion_album_image_binding_test.dart](../../test/companion_album_image_binding_test.dart)

上述为定位起点，不代表覆盖全部调用者。历史教训及证据见 [回归索引](REGRESSIONS.md)；执行方式见 [验证导航](VERIFICATION.md)。

人工/真机重点：生成失败重试、同图只入库一次、删除后导出、长图/多图与窄屏识图弹窗。

## +442 多图展示

[chat_attachment_gallery.dart](../../lib/features/chat/chat_attachment_gallery.dart)只负责App同一消息附件分页，默认第一页，横滑切图、圆点标记，识图状态对应当前图。单图沿用原缩略图尺寸；图片区固定高度避免横滑时聊天跳动。异步识图更新保留页码，附件身份变化重置；点开图仍走原放大入口。相册保存仍由原识图/用户要求流程决定，新增分页不增加收藏按钮，也不改变模型所见顺序或存档。悬浮原生列表保持原展示。

回归：[chat_attachment_gallery_test.dart](../../test/chat_attachment_gallery_test.dart)，覆盖分页/操作目标/状态更新/批次变化、单图、窄屏大字体下纵向聊天滚动；保留原缩略图回归。真机检查横滑、放大返回、上下滚动和混合长宽图片。

## +443 悬浮图片

原生[OverlayImageGallery.kt](../../android/app/src/main/kotlin/com/aicompanion/localfirst/OverlayImageGallery.kt)显示同条消息当前图片和圆点，横滑切换，纵滑释放给聊天列表。单图沿用原样。Service仍通过原异步缩略图tag/window epoch防迟到回灌；页码按消息及附件路径组暂存于当前窗口，换组重置、关闭窗口释放，未新增识图或存储行为。回归[OverlayImageGalleryTest.kt](../../android/app/src/test/kotlin/com/aicompanion/localfirst/OverlayImageGalleryTest.kt)覆盖切换/边界、纵滑、取消、恢复页码和缺图。

## +447 收集表情

入口：CollectedStickerStorage、CollectedStickersPage、QqCollectCandidate。统一固定pack ID companion-collected-v1，caption复用现有语义字段，来源qq/web/album/user用于筛选；不新增自动小类。单张上传和手动相册添加由用户填写语义，QQ在原回复调用中返回收藏候选和语义，联网在原识图评估中返回collect_sticker/sticker_caption；不新增逐图付费调用。自动开关在“收集的表情”。

收藏先提交共享原图所有权，再插入SQLite索引，崩溃只会留下保守持有的额外引用，不能出现已提交索引指向不存在原图；收藏包扫描时会核对索引并清理这种额外映射，再执行原有迁移与校验；其他图库仍保持精确清单检查。单图6MB，PNG/JPEG/GIF/WebP，解码校验与尺寸限制，完整动画原件保留；内容hash去重，不因跨来源再复制图片。+467 主存档使用仅配置格式，收藏原图与编辑语义由独立 ZIP 保存。旧 v3 存档支持从收藏页面单独提取，常规恢复保留本机收藏。

回归：collected_stickers_v042203_test.dart、portable_snapshot_v04256_test.dart、原shared_stickers与sticker_workbench测试。必须验证收藏→重启→选用→删除来源→备份恢复，语义编辑与开关。自动收藏失败不宣称成功、不回退原图保存；QQ收藏不依赖多人复读门槛。

+447验证入口：`collected_stickers_v042203_test.dart`、`sticker_workbench_v04274_test.dart`、`portable_snapshot_v04256_test.dart`。联网收藏在写入前复核当前任务与相册原图归属；QQ复核会话与识图记录。已通过完整CI3533项测试，真机待验。v3存档须使用+447及后续兼容版恢复，旧APK不支持；历史v1/v2仍可导入。

## +448 相册表情入口
只查询saved、非NSFW、原图stored且有效标签含sticker的相册项；手动标签同等生效。过滤先于40条分页，使用saved_at/id游标，避免最近200条截断。入口直接读取CompanionAlbumStorage缩略图，cacheWidth168，不生成副本；按收集库原图hash标记已收藏。QQ直接收藏与联网先相册后独立选择的流程保留。验证：album_sticker_picker_v042204_test.dart（旧图可达、手动增删标签、无原图/删除排除、同时间/新增记录分页）。

收集的表情使用独立 ZIP 合并导入，内外入口均识别；主存档保留本机收藏与手改语义。

+472 收藏页和独立 ZIP 导出共用一次操作内的原图对照表。删除收藏同步清理该图语义覆盖；重复导入保留本地描述。

## 分享 B 站视频（+528）

普通聊天的加号可选分 P、填写附言并管理当前任务。网络策略涵盖媒体与第一通道请求。入口在 `lib/features/video/shared_video_task.dart`，媒体断点见 Android `SharedVideoDownload.kt`。验收用 `shared_video_task_test.dart`、`shared_video_source_test.dart` 和 `SharedVideoDownloadTest`。真机按总账 +528 复测切网、后台、暂停与重启。

+529 视频任务在本机重启时可接续。恢复提交会更换数据库内的视频任务标识，旧任务、分享卡及迟到回调一起失效。当前存档未收录视频阅读结果。立绘区左上角显示整条阅读任务的估算进度；结果保存后收起。

+530 已完成的每次视频分享以独立 ID 保存。BV、CID 和分 P 对应本次所选版本；摘要、每分钟的分析和证据随备份恢复。未完成任务和媒体轨保留在本机私有工作区。恢复事务提交会使旧任务失效。菜单「能力 → B站视频记录」可查看和删除。普通聊天按标题、BV、分 P 或近期指代读取匹配资料。

+532 媒体下载只在原有 B 站/CDN 域名范围内手动跟随 HTTPS 跳转，每次请求最多四跳，绑定同一允许的网络。断点核对最终主机、端口、路径、强 ETag 和长度。现有失败红字可显示失败阶段、主机与 HTTP 返回码或连接、读写原因，不写入签名链接。普通接口及模型请求继续单独处理跳转。

+533 视频记录分 B站和手机相册来源。相册授权与必须临时复制时的文件只属于本次阅读，原片及 URI 不随备份走。已有对话时尊重静默窗口，普通问答与主动视频回应共用一次待回应标记。B站媒体请求按选中的 BV 和分 P 提供来源页。

B 站从稿件详情取得标题、所选分 P 的 CID 与时长，缺少完整目录或详情暂时返回 HTTP 5xx 时读取独立 pagelist。仅 UP 主可见等明确拒绝直接显示。下载默认使用 +533 的音视频分轨；公开稿件所有候选视频节点在零字节阶段都返回 403 时，请求同一 CID 的 HTML5 单文件 MP4 一次。已写入的 MP4 保留格式标识，继续时使用同格式。+534 的 yt-dlp 实验可在 e85db03 查阅。


### +542 分享视频

首读以分钟保存检查点，镜头切换后选择稳定的代表帧，页内保留原片时码；低清轨以实际分辨率为限。相册和 B 站的可用对白保留来源及时间，未覆盖时段按需转写。按秒追问关联一条已读分享，复用本机原片或在许可网络上重新取得同一分 P。相册失权时在该视频记录页重新选择。核对原片、用户纠正、首读时段各有来源。新分享登记和同一任务的底层重下载使用不同入口，已送达的首回和读后回执独立。

Redmi 取证可用脱敏诊断的 sharedVideoSampling 查看最近两条已完成分享的实际送帧时间和分镜页格数，和 sharedVideoReplies 的匿名卡号对照。未留存的旧版字段不作推断。下载诊断按路由和阶段区分。重点复核在 Wi-Fi/蜂窝/VPN 切换中同卡继续、超时和域名解析失败的有限备用、CID/字节校验，以及含 QQ 回执的本片纠正。实时镜头沿用其独立的选帧与开口节奏。

点歌提交和原用户消息在同一事务保留请求；仅原设备可接手，存档不携带待登记请求。卡内确认核对任务和尝试，聊天确认仍要求相邻。复用成品按音色、唱法、范围、音高及录音版本决定，同一合唱成员和分享短链都要覆盖。视频回看先确定标题、稿件及分 P，再定位分钟和秒；新分享重置移动数据与附言，续做沿用原授权及完整轨道。相册文件版本变化时重新选片。相关回归在 video_share_recovery_test、singing_job_lifecycle_test 和 qq_singing_requests_test。

+560 歌曲调号存入录音属性。+560 从成品新建版本时，固定原音源、音色和选段，按同一时间轴换声与处理伴奏，旧版人声升八度保持兼容。口型在各自 WAV 中。

+561 同调保存只改署名和标题。移调版切回原调仍建新录音。群申请改由有效申请事务授权，不能依赖虚构用户消息。复用已有成品时保留本地卡名。回归见 singing_job_lifecycle_test 和 singing_request_panel_test。

房间独立插图使用 `IllustrationClient.generatePrepared` 复用地址校验、图片和 ZIP 解码。存储使用共享媒体锁及 `room_art_media:` 专属引用。不创建普通聊天附件、相册记录或手机照片。备份压缩与孤儿清理均需检查该引用。详见 [房间插图](ROOMS.md)。

### +609 便携备份

快照只在导出副本中跳过确无引用的媒体，复用回收判断，保护聊天、房间、相册、日记、创作、活动、背景与待提交文件。常规取库和本机文件不受影响。回归入口为 `test/portable_snapshot_v04256_test.dart`。

### +611 视频、镜头与聊天识图

- 视频按分钟分析。多图 8192，单图或文字 4096。超过 12000 字符时按长度及最多八段分组，合并与最终总结各 4096。合并结果凭输入和附言摘要保存在已有任务检查点。整片完成沿用原来的原子归档，不缓存密钥和原图到任务清单。
- 明确关注字幕时，原生字幕带最多检查 48 个位置，保留 16 条裁片。画面采样、站方字幕、转写和推测须分清。原文与笔记分别保留。聊天及定点复核优先展示匹配原文与时间附近文字。video.read 用 minute 从 0 选择时段，char_offset 只用于同一分享同一段的后续页。
- 连续观察和一瞥 1024，主动提问与按时点复核 2048。镜头的 reply、复核的 recognized 必须在路由记录成功前验证。识别失败时不写入半段观察。连续观察允许没有想说的话。
- 普通附图以缩略图为主，长图或明确读字时，校验同一原图摘要，在本地按方向生成有交叠的限尺寸分图。单次提交，识图文字和场景分开，相册只用场景。QQ、相册独立识图及作品复核保留各自预算。
- 视觉结果在 VisionResult 核验。新路径只对明确 length 做一次扩量重试。末端格式损坏可按原预算纠正，二者共享一次机会并沿用原时限，429 不触发格式纠正。第一通道 firstChannelRoutes 与千问 qwenVisionRoutes 分开记录。脱敏诊断仅新增白名单任务、分钟、预算、用量、结束和失败分类。缺少计量不视为零。回归入口为 vision_reliability_v611_test.dart、video_storyboard_read_test.dart、lens_session_test.dart 及 first_channel_vision_plan_test.dart。

### +612 视频理解、时间与随行观察

- `VideoStory` 按分钟取同一任务内的已有笔记。前情摘录只作参考，当前画面、对白和用户附言分开标明。超过 12000 字符的长片沿用原分组与检查点，最终整理额外对照各段摘录、重复引语及按分钟分配的字幕或转写文字。整片笔记单独存档，主动聊天才按角色口吻选细节。剧情、剪辑、科普按素材判断，不能将歌词、附言或跨帧猜想当成角色对白。
- 常规取样仍最多 18 格。快切超额时保留原先前 16 个优先位置，至多两格补稳定、前后有切换且有细节的短镜头。首读附言最多定位两个不同分钟，各加一张重点帧，同一分钟只加一张。均匀对照不变。暂停后在验证授权、来源与时长后仅为未完成且未转写的缺口准备音轨。只剩总结时跳过字幕和音轨准备。
- `video_review_time.dart` 统一时码、汉字数字和简写。已绑定的一条分享可按两个时点独立选笔记，裸数字不定位，采样元数据不参与内容打分。明确复看仍只向一处取邻近帧。补充只依据能核对的用户原话，同一条笔记可带两个时点，保留旧 time_ms。已有记录不重写，不把提问位置当成画面确已采到的证据。
- `VideoAsr` 使用第一通道会话和视频网络权限，订阅用 MiniMax [语音识别](https://platform.minimax.cn/docs/api-reference/speech-to-text) 的 multipart 协议，基础配置用原 tools/asr。订阅单接口不支持不应禁用视觉。真机核对 firstChannelRoutes 的 video_asr，不导出音轨、转写内容或密钥。随行识图失败后只保留重试资格，取实时画面失败则跳过。上一段互动与单帧排除分开，关联引用随源片段排除。
