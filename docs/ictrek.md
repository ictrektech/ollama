# ictrek Ollama

此 fork 将 `ollama_server` 的 gateway 能力内嵌到 Go 服务。容器内 `11434` 和 `11535` 共用同一服务、模型调度器和路由，两个端口的功能相同。原生 API、OpenAI API、JSON `/metrics`、`X-Task-Id`、请求级原生 `options`、客户端断连取消和 Model Hub 注册均由 Go 实现。

独立二进制默认仍只监听 `OLLAMA_HOST`；设置 `OLLAMA_COMPAT_LISTEN=0.0.0.0:11535` 开启第二个端口。镜像默认开启两个端口。

## Rerank API

`POST /v1/rerank`、`POST /rerank`、`POST /api/rerank` 是同一接口，使用 vLLM/Cohere/Jina 风格的请求与结果格式：

```sh
ollama pull qllama/bge-reranker-v2-m3:q8_0
curl http://localhost:11434/v1/rerank -H 'Content-Type: application/json' -d '{
  "model":"qllama/bge-reranker-v2-m3:q8_0",
  "query":"What is the capital of France?",
  "documents":["Bananas are yellow.","Paris is the capital of France."],
  "top_n":1,
  "return_documents":true
}'
```

返回 `{"model":"...","object":"list","results":[{"index":1,"relevance_score":0.9,"document":{"text":"Paris is the capital of France."}}],"usage":{"prompt_tokens":123,"total_tokens":123}}`，数值仅为格式示例。`index` 始终对应原输入顺序；结果按分数降序排列。`documents` 可传字符串数组或 `{"text":"..."}` 对象数组；`top_n` 不传则返回全部，传入时必须为正数。`return_documents` 默认 false。

支持 rank-pooling GGUF 交叉编码器及 Qwen3-Reranker；旧 BERT GGUF 的单输出分类头也会被识别。Qwen3 示例：`ollama pull AuditAid/Qwen3_Reranker:0.6B_Q8`。BGE 的分类头 logits 经 sigmoid 转为 0..1 分数，Qwen3 使用训练时 prompt 的 yes/no softmax 概率。普通 embedding 模型不作为 reranker。长输入超过后端上限会返回错误，不悄悄截断或用 embedding 第一维代替分数。

可选 Ollama 扩展：`options`、`keep_alive`；以 LM logits 评分的 Qwen3 版本可用 `instruction` 改变检索任务说明。`options.num_ctx`、`num_gpu` 等按原生请求处理。

WeKnora 可选择通用 OpenAI 兼容 provider，Base URL 填 `http://<service>:11434/v1` 或 `11535/v1`，rerank score scale 选 `probability`。无需 Ollama embedding 适配器。WeKnora 已有的 `provider: ollama` 和 local rerank 行会转为同一通用协议，旧 `ollama_rerank_template` 被忽略。

## Gateway 兼容

- `/v1/chat/completions` 和 `/v1/completions` 接受原生 `options`，其优先级高于映射的 OpenAI 采样参数；支持 `keep_alive`、`think`、`format`。chat 支持 `max_completion_tokens`。
- 保留客户端 `X-Task-Id`，缺省自动生成；响应头返回同一 ID，并在 CORS 中允许、暴露该头。
- `/metrics` 保留旧 gateway 的 JSON 字段：`active_slots`、`total_slots`、`available_slots`、`slot_usage`、`active_by_model`、`phase`、`phase_by_model`、`model_metrics`、`requests`。统计覆盖本地原生 Chat/Generate、其 OpenAI 路径及 rerank。生成中 token/s 为估值（`estimated:true`），最终使用原生 token/duration；请求完成、出错或断连会移除活跃记录。排队及加载阶段仍显示为 prefill，槽位总数来自 `OLLAMA_NUM_PARALLEL`，默认 1。
- `MODEL_HUB_REGISTER_URL` 为空时不注册；沿用 `MODEL_HUB_SERVICE_ID/NAME/BASE_URL/GATEWAY_URL/ROLE`、`MODEL_HUB_REGISTER_ATTEMPTS`、`MODEL_HUB_REGISTER_RETRY_INTERVAL` 和原 metadata 环境变量。默认 base/gateway URL 均为 `http://<hostname>:11434`；两个端口等价，可显式设置 gateway URL 为 `11535`。

## Model Hub 预加载

沿用 `OLLAMA_PRELOAD_MODEL/MODELS`、`OLLAMA_PRELOAD_ENABLED`、`OLLAMA_PRELOAD_MODE`、`OLLAMA_READY_WAIT_SECONDS` 和 `OLLAMA_KEEP_ALIVE`。Go 启动生命周期会按需拉取并预热模型，原子写入 `MODELS_BASE_DIR/shared/tasks/preload-*.json` 的下载进度、速度、ETA 和状态。`rerank` mode 使用标准 `/v1/rerank`；Compose 直接运行 `ollama serve`，无需 Python 或 uvicorn。拉取/预热在后台进行，服务继续可用。

## 构建与发布

Ollama fork 基于上游 `v0.40.19`。新版本的 L4T 镜像使用 JetPack 6。仍使用 JetPack 5 的设备继续使用已有的兼容版本。

GitHub Actions 的 `ictrek Linux release` 并行运行 AMD64 和 ARM64 两条流程。AMD64 编译 `base` 和 `cuda13`。ARM64 编译 `base`、`cuda13` 和 `jetpack6`。各架构收齐自己的组件后立即打包和验证，再构建该架构的镜像。重复运行同一候选版本时，输入相同且已完成的 GPU 组件可复用。通用 CUDA 13 加速需要兼容的宿主 NVIDIA 驱动。

在本机执行以下命令：

```bash
bash scripts/ictrek_release.sh build v0.40.19_20261203
bash scripts/ictrek_release.sh release v0.40.19_20261203
bash scripts/ictrek_release.sh status
```

`build` 手动验证，`release` 推送版本 tag，由 GitHub Actions 构建并将三个镜像推送到 SWR、登记飞书，最后发布含两套主包和 JetPack 6 附加包的 GitHub Release。已取消或失败且未发布的版本可用 `retry` 重试。发布工作流需要 `SWR_USERNAME`、`SWR_PASSWORD`、`FEISHU_APP_ID` 和 `FEISHU_APP_SECRET`。

### 测试机构建

在匹配的构建机上将 fork 源码同步到 `~/dev/repos/ollama` 下干净的版本目录，避免旧版本已删除的文件混入 Docker 构建。llama.cpp 版本以 `LLAMA_CPP_VERSION` 为准，在本地按文件名顺序应用 `llama/compat/*.patch`，再同步至构建机的 `~/dev/build/ollama`。使用 `ICTREK_LLAMA_CPP_SOURCE` 指向准备好的源码，可让 BuildKit 直接使用它。通过 `ICTREK_NATIVE_BUILD_JOBS` 限制内存较紧的构建机的并发编译数。

构建机无法直连基础镜像仓库时，可用 `ICTREK_ALMALINUX_IMAGE` 指定事先导入的同版本镜像。工具下载受限时，可将 Dockerfile 和 `go.mod` 所固定的 CMake、Ninja、Go 对应架构工具准备在本地，按 `cmake/`、`ninja`、`go/` 的结构同步到构建机，并将 `ICTREK_BUILD_TOOLCHAIN` 指向该目录。NVIDIA 软件源中无法下载的 CUDA RPM 可以同步到该目录的 `rpms/cuda12/` 或 `rpms/cuda13/`，由 DNF 随对应组件安装。

```bash
export ICTREK_LLAMA_CPP_SOURCE=/path/to/prepared/llama.cpp
bash scripts/ictrek_build.sh build amd64 base v0.40.19_20261203 /path/to/components/amd64-base
bash scripts/ictrek_build.sh package v0.40.19_20261203 /path/to/components /path/to/dist
```

在 `package` 末尾加 `amd64` 或 `arm64` 可在匹配的构建机只打包该架构。打包生成对应架构压缩包和 `sha256sum.txt`，可用这些产物在匹配的构建机测试镜像。

## 镜像与飞书

`scripts/build_image.sh` 已迁入此 fork，从经校验的 fork Release 包组装纯 Go 镜像，不包含 Python gateway，不下载官方二进制。脚本直接在构建机器执行；同步由调用者负责，脚本不运行 SSH、rsync 或 Git。

```sh
bash scripts/build_image.sh --target amd --version v0.40.3_20261012 --package-dir /path/to/release-assets
bash scripts/build_image.sh --target arm --version v0.40.3_20261012 --package-dir /path/to/release-assets
bash scripts/build_image.sh --target l4t --version v0.40.3_20261012 --package-dir /path/to/release-assets
```

| Target | Runtime base | 默认飞书 sheet |
| --- | --- | --- |
| amd | Ubuntu 24.04 | AMD_with_cuda |
| arm | CUDA 13.0.2 / Ubuntu 24.04；用于 ARM CPU、通用 ARM CUDA、Thor 和 DGX Spark | ARM_with_cuda、ARM_without_cuda、SOPHON_bm1688、thor_spark |
| l4t | L4T JetPack R36.4.0 + JetPack 6 后端 | l4t |

镜像仓库和组件列继续为 `swr.cn-southwest-2.myhuaweicloud.com/ictrek/ollama_server` / `ollama_server`。新版本构建 `amd_YYYYMMDD`、`arm_YYYYMMDD` 和 `l4t_YYYYMMDD` 三份镜像。ARM CPU 节点使用普通容器运行时，带 NVIDIA GPU 的节点使用 NVIDIA runtime。为了兼容 V-Scheduler 的包脚本，`thor_spark` 表使用 `thor_YYYYMMDD` 标签，它和 `arm_YYYYMMDD` 指向同一个镜像摘要。旧的 `thor` 和 `thor_spark` 构建参数也会构建通用 ARM 镜像。二进制版本保留 `X.Y.Z_YYYYMMDD`。同平台同日期重发会覆盖该 tag。

`--no-publish` 只构建；`--dry-run` 只显示计划；`--sheet-title` 可重复指定。发布流程为 build → 双端口容器检查 → push → manifest 检查 → 写飞书 → 精确读回。构建机需要已配置的 SWR Docker 登录和飞书写入凭据。固定 spreadsheet ID 为 `Htotsn3oahO1zxt73YMcaB1zn8e`，飞书凭据来自 `FEISHU_APP_ID/SECRET` 或构建主机的 `~/.feishu.json`。

真实模型验证入口：`python3 scripts/verify_gateway.py --binary /path/to/bin/ollama --work-dir /path/to/isolated-test`。它使用独立模型目录和 19134/19135 端口，测试 BGE/Qwen3 rerank、Model Hub 默认 `qwen3.5:2b` QA、原生/OpenAI chat、completion、embedding、SSE 取消和共享 metrics；不会重启已有服务。GPU 驱动和加速行为仍需在对应硬件验证。

### Scheduler stop confirmation

`POST /api/scheduler/confirm-stopped` accepts `{"model":"<native model>","nonce":"<32 character challenge>"}` on both listeners. It refuses while native HTTP inference is active, requests unload of that model, then passes a probe through the native loading loop. A positive receipt requires that loading has finished, the model runner has been removed after process close, no load is queued, and no native process-close error was observed. The response echoes the model and nonce and sets `protocol_version: 1`, `stopped: true` and `native_exit_barrier: true` only when that barrier completes. A timeout returns an unconfirmed receipt; it never counts as stop evidence. A process-close failure blocks positive receipts until the service restarts.

This lets the owning V-Scheduler recover interrupted requests without dropping an unknown computation merely because its lease expired. Existing inference and model-management APIs are unchanged.
