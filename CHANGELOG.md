# Changelog

Kumone-LX 定制版版本记录（基于 missuo/kumone）。完整改动说明见 [README_MODIFICATIONS.md](README_MODIFICATIONS.md)，架构与排查见 [TECHNICAL_NOTES.md](TECHNICAL_NOTES.md)。

## 0.3.5 - 2026-12-08

0.3.4 实测 7 个音源可用（fish/suyin/qdy/jiexiang/qingliang/xinglan/yuningxi），继续压缩误判与日志噪声。

### 诊断准确性
- **`[kw] undefined` 修掉**：`message` 属性是 `undefined` 时 `?.toString()` 得到字符串 "undefined"，被当成有效信息。现在判 `isUndefined`/`isNull`，退到 stack 首行，再退到「脚本 reject 了空值」
- **超时不再无诊断**：`resolveForPlatform`/`search` 的 `asyncAfter` 超时分支补 `[kw] 超时 4.0s 未返回`。之前一堆「无返回」其实全是超时
- 单平台预算 3.0s → 4.0s；测试总预算上限 8s → 12s（并发 3，9 个平台能跑完 3 轮）

### 日志
- 测试失败详情只由 `testSource` 汇总一条，`resolveWithSource` 不再每个探针刷一遍
- 新增测试总结：`全部完成：7/19 可用 耗时 48s [fish,yuningxi,...]`
- 播放日志：音源列表只在变化时打完整，其余打 `解析开始 启用19 黑名单1`
- 日志上限 600 → 2000 条（一次全量测试就 100+ 条，600 条两轮就滚掉了）

## 0.3.4 - 2026-12-08

修 0.3.3 仍闪退（日志停在「ikun音源 上报平台 3 个」后 3 秒）。

### 根因：releaseContext 没让在飞的回调失效
`releaseContext()` 只清了 `context`，没有递增 `shimGeneration`。ikun 脚本顶层有
`if (UPDATE_ENABLE) checkUpdate();`——一个不 await 的后台请求。测试结束调用
`releaseContext()` 释放 JSContext 后，这个请求的 completion 仍然通过代次检查，
对着已释放的 context 调 `JSValue` → `EXC_BAD_ACCESS`。

修复：`releaseContext()` 第一件事就是 `shimGeneration += 1`。

### console 参数类型
`console.log` 的 block 声明成 `(String) -> Void`，JSC 会对参数做隐式 toString。
脚本传对象/undefined 时可能崩。改成 `(JSValue?) -> Void`，并补齐
`group/groupEnd/table/trace/dir/time/timeEnd/assert`（ikun 调 `console.group`，
缺失就是 TypeError）。

### JSON 响应解析成对象
官方 mobile 宿主把 JSON 响应解析成对象再交给脚本：ikun 直接读 `body.code`/`body.url`，
huibq/qdy/xinghai 同理。之前返回字符串，`body.code` 是 undefined，ikun 必抛
「unknow error」。所有用 `JSON.parse` 的脚本（suyin/qingliang/jiexiang/xinglan/helloworld）
都写了 `typeof body === 'string'` 判断，返回对象不会破坏它们。

## 0.3.3 - 2026-12-08

修 0.3.2 仍闪退（日志停在「长青 上报平台 5 个」），并让音源测试并发。

### 闪退：JSValue 跨脚本生命周期
0.3.2 只给 `request`/`send`/`on` 的**入口**加了代次检查，异步出口漏了三处：
- `URLSession` 完成回调仍会 `safeCall(callback, ...)`，callback 属于已释放的旧 JSContext → `EXC_BAD_ACCESS`
- `setTimeout` 的 `DispatchWorkItem` 被 cancel 后仍会执行，`fn` 是旧 context 的 JSValue
- Promise 的 `then` 回调里 `value.toString()` 在 engine 队列外执行

现在 `safeCall` 强制传代次，request completion / timer / then 全部先校验 `shimGeneration`。

### 并发测试
- 新增 `testAllConcurrently`：每个音源一个独立 `LXSourceEngine`（独立 JSContext），并发 3 个
- 跑完 `releaseContext()` 立即断环 + GC，避免并发把内存打爆
- 19 个音源从串行 2.5 分钟压到 40 秒左右
- 测试路径 `ignoreCooldown: true`，不会因为前面的失败把后面的平台判死
- 播放路径恢复失败冷却（0.3.1 并发改造时漏了写入）

## 0.3.2 - 2026-12-08

修测试中途闪退，并把宿主协议剩下 5 处与官方 preload 的差异补齐。

### 闪退
- `loadScript` 切脚本时没清 `timers`：旧脚本的 `setTimeout` 回调在已释放的 JSContext 上执行，JSC 直接崩（日志停在「幻音 上报平台 4 个」）
- 断开 `ctx → lx → send/on block → ctx` 循环引用，并在切换时 `JSGarbageCollect`。不断开的话每切一个音源泄漏整个 JS 堆，19 个音源连续测试必被 Jetsam 杀掉

### 协议对齐（官方 user-api-preload.js）
- `lx.send()` / `lx.on()` 返回 **Promise**（之前返回 `true`，脚本 `.then()` 直接报错）
- `lx.request()` 返回**取消函数**（之前返回带 `.abort` 的对象，脚本 `cancel()` 报错）
- `utils.crypto.rsaEncrypt` **真实实现 RSA/ECB/NoPadding**（之前原样返回明文，签名必然错，野花/野草因此全平台 Error）
- `utils.buffer.from` / `randomBytes` 返回**真 Uint8Array**（之前是普通数组，`.buffer`/`.byteLength` 失效）
- `utils.crypto.md5` 严格对齐 `encodeURIComponent` 白名单（之前中文不编码，签名错）

### 其它
- 过滤 `local` 平台：helloworld 上报了它，每次抛「[local] 不支持」还盖掉其它平台错误
- 验证失败带具体原因：`HTTP 403` / `片段仅 300KB` / `估算时长 30s，歌曲 269s` / `audio/ogg .ogg`
- JS 异常取 `message` + `stack` 首行，不再只有 "Error"
- 版本 0.3.1 → 0.3.2

## 0.3.1 - 2026-12-08

修 0.3.0 实测暴露的问题：测试只试到 1-2 个平台就超时、能用的音源没被启用、SSL 被拒。

- **并发解析平台**（并发 4）：日志里 hyw 上报 9 个平台，旧实现 5 秒只试到 3 个；现在 9 个平台 4 秒内试完
- **测试预算改为主探针 75% / 备用 25%**：旧实现三首探针平摊，每首 1.7 秒，一个平台都没试完就判失败
- **测试全部改用「当前播放音质」**：酷我 128k 返 410、320k 返 ogg、flac 正常，固定测第一档没有意义
- **测试通过的音源自动启用**：日志里 fish/suyin 明明 ✓，却不在 enabledKeys，播放时 17 个音源全灭
- **宽松 TLS**：音源 API 大量自签证书/不完整证书链，默认 URLSession 报「SSL错误，无法建立安全连接」（ikun/jiexiang/xinghai 全因此失败）
- **成功过的音源优先**：会话内按成功次数提前，第二次播放不用从第一个开始扫
- **失败冷却 180s → 60s**：之前一首歌失败，后续 3 分钟所有歌都直接跳过音源
- **诊断按平台收集**：不再只剩最后一个平台的错误，也不再显示「已加载，平台: ...」这种噪声
- **更新按钮移到列表顶部**：和音源数量同一行，不用往下翻
- 预算默认值换新键：测试 12s、每源 8s、总 30s（老键保留用户旧值会导致仍然不够）
- 版本 0.3.0 → 0.3.1

## 0.3.0 - 2026-12-08

音源解析整体重写，对照 `Lx_Music_Decrypted.ipa` 的 `user-api-preload.js` 逐条对齐。

- **JSContext 缓存**：同一音源同一脚本只 evaluate 一次，脚本内部缓存/异步 inited/token 全部保留。此前每首歌重建 context，639KB 的 fish 脚本光解析就吃掉大半预算
- **异步 inited 等待**：野草/grass 这类要远程拉配置才 `send(inited)` 的脚本不再被判「上报平台 0 个」
- **request 支持 form / formData / binary**：jiexiang、xinglan 的 POST 请求不再因为缺 body 必然失败
- **musicInfo 补全**：补上 songmid/mid/hash/rid/copyrightId/albumName/album/interval/duration/meta。此前 grass 对网易云也读 `songmid`，请求 URL 里直接出现 `undefined`
- **平台顺序改为 kw → wy → tx → kg → mg**：实测溯音/轻量/fish 的酷我通道最容易出链，网易云通道大量走第三方 API 经常「获取失败」
- **容器格式检查**：AVPlayer 不支持 Ogg/Opus/WebM/APE/WMA。酷我 320k 固定返回 `.ogg`，旧实现只验证 HTTP 状态码 → 验证通过却播不出来 → 整首歌被跳过。现在识别到不支持格式自动换音质档位（320k → flac）
- **搜索匹配打分**：跨平台解析先按「歌名+歌手」搜索，再用歌名/歌手/专辑/时长打分选最优，替代「取第一条」。解决播放 Live 版/翻唱/DJ 版
- **URL 验证改流式读取**：最多读 2KB 即断开。旧实现 `data(for:)` 遇到不支持 Range 的 CDN 等于把整首歌下载一遍
- **失败冷却细化到「音源+平台」**：一个平台坏不再封掉整个音源
- **换源重试**：LX 音源 URL 加载失败时先换下一个 LX 音源，不再直接跳到内置解锁源
- **音源测试重写**：直接复用播放的解析实现，多首探针（晴天/稻香/起风了）共用每档预算，任一成功即通过；测试忽略播放留下的冷却
- **音源更新**：记录来源 URL，检查远端 `@version`，支持单个/一键更新；列表显示 `旧版本 → 新版本`
- 新增设置：播放解析每源超时（默认 8s）、整首歌总预算（默认 20s）、不播放试听片段

## 0.2.9 - 2026-11-29

- 音源测试超时改为整体 deadline：设 5 秒即整档最多 5 秒，不再按平台串行累加到 20 秒
- 播放链路去掉 Referer（与下载一致），修复 VIP 歌曲「LX 验证通过却跳过」

## 0.2.8 - 2026-11-29

- 音源测试改回「数字 id 优先」（与真实播放一致），search 降为兜底
- 本地 node probe.js 实测：search 会命中「晴天 (Live)」等错误版本导致 musicUrl 失败；数字 id 在 suyin/fish 等音源正常取链
- 失败诊断改为记录真正失败平台，不再被后续平台覆盖

## 0.2.7 - 2026-11-29

- 音源测试改为「先 search 拿真实 musicInfo（songmid/hash/rid）再 musicUrl」，对齐 LX 客户端真实流程
- 修复测试假阴性：此前硬编码失效的网易云 id + 缺 songmid/hash，导致可用音源被误判失败
- 每档音质遍历所有上报平台，任一成功即通过（与播放行为一致）

## 0.2.6 - 2026-11-25

- 修复下载超时 -1001：网络访问权限拆分（廉价/受限网络放行），仅蜂窝受设置控制
- 播放列表加入当前播放曲目并自动定位、高亮
- 音源显示真实名字（如「LX·溯音音源·kw」）而非 kw/mg 缩写
- 过滤酷我「仅可在最新版播放」试听提示音片段

## 0.2.4 - 2026-11-25

- 修复 URL 验证误杀 JSON API 端点型音源（跟随 302、解析 JSON 中真实直链）
- 下载全链路日志接入诊断系统
- 播放列表已播放与待播放合并显示、点击回跳
- 历史推荐整行可点击播放
- 日志上限 600 条、导出加分类筛选
- 新应用图标（SVG 源文件 docs/icon.svg）

## 0.2.3 - 2026-11-25

- 下载注入浏览器 UA、延长超时，卡死释放队列
- 日志导出预览限 200 条解决卡顿
- 音源测试支持自定义超时与音质多选

## 0.2.2 - 2026-11-25

- tab 选择持久化，隐藏推荐重启不再复现
- 第三方音源播放注入 header，修复 VIP 歌 LX 成功后跳过
- 音源测试失败不再自动停用

## 0.2.1 - 2026-11-25

- 沉浸播放页显示来源与音质
- 音源失败冷却黑名单，加速官方失败后的切换
- 隐藏 tab 全部放开、下载回退 LX 音源

## 0.2.0 - 2026-11-25

- mini player / 播放页显示实际播放来源与音质
- 重写 README，新增 TECHNICAL_NOTES
- 确认 macOS 条件编译代码对 iOS 无影响

## 0.1.x - 2026-11-24 ~ 11-25

- 每日推荐历史存档、LX 自定义音源导入与测试
- 官方 eapi 风控头修复（iOS 客户端标识）
- 播放诊断日志系统（追加式落盘、可导出）
- 音质档位与官方对齐、音源 URL 真实验证
