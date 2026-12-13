![RED-SNOW-5.3-Flash: native inference recipe on 2 × DGX Spark GB10, TP=2, EXL3 4.91 bpw, fp8 KV, DFlash2](assets/redsnow-hero.png)

# RED-SNOW-5.3-Flash on two DGX Sparks

Serve [RED-SNOW-5.3-FLASH](https://huggingface.co/Blackfrost-AI/RED-SNOW-5.3-FLASH-BF16), Blackfrost-AI's
cyber-operations finetune of GLM-5.3-Flash, from two NVIDIA DGX Sparks joined by one QSFP cable, behind an
OpenAI-compatible API, with everything inside Docker.

- **Model:** vcruz305's [EXL3 SAGE 4.91 bpw pack](https://huggingface.co/vcruz305/RED-SNOW-5.3-FLASH-EXL3-SAGE-4.91bpw)
  (36 shards, ~186 GiB). It is split across both GPUs by tensor parallelism (TP=2), with Inco AI's
  [DFlash2](https://huggingface.co/incoai/GLM-5.3-Flash-DFlash2) drafter for speculative decoding.
- **Engine:** [TensorFold](https://github.com/ashhart/TensorFold) 1.1.9's native Zig + CUDA server, from this
  project's fork [`justincasey/TensorFold` tag `redsnow-native-v1.1.0`](https://github.com/justincasey/TensorFold/tree/redsnow-native-v1.1.0)
  (`ae6404e5`), built into one Docker image.
- **Lifecycle:** one container per Spark, started and stopped from rank 0 with two scripts. Nothing is installed on
  either host.
- **Weights:** stored once, on rank 0. Rank 1 reads them over NFS on the QSFP link.

```bash
./start_with_env.sh          # build/ship the image if needed, start both ranks, wait for the API (~4 min)
curl http://<rank0>:8888/v1/models
./stop.sh                    # stop both ranks, keep their logs
```

## What you need

- **Two DGX Sparks** (GB10, 128 GB) on DGX OS, with nothing else on their GPUs. Each rank holds ~100 GiB.
  Call them **rank 0** (serves the API, holds the weights) and **rank 1**.
- **One QSFP cable** between them, addressed on both ends ([The link](#2-the-link)).
- **Docker with the NVIDIA runtime** on both Sparks (`docker run --gpus all` works; DGX OS ships it), and your user in
  the `docker` group.
- **Key-based ssh from rank 0 to rank 1** (`ssh-copy-id <rank1>`). Every command runs on rank 0.
- **The kernel NFS server on rank 0** (`nfs-kernel-server`, active on DGX OS) and sudo there once, to share the
  weights with rank 1.
- **~190 GiB free on rank 0** for the pack and drafter, plus Docker space for the first build (the CUDA devel image
  and build cache: tens of GiB, `docker builder prune` reclaims it). Rank 1 needs only the ~4 GiB image.
- **Internet on rank 0** for the first image build (GitHub, ziglang.org, PyPI, Docker Hub).

## Deploy

### 1. Get the weights (rank 0)

Download the pack and the drafter at the revisions this recipe was measured with, anywhere on rank 0. The
`hf` CLI comes with `huggingface_hub`; `uvx` runs it without installing anything:

```bash
uvx --from huggingface_hub hf download vcruz305/RED-SNOW-5.3-FLASH-EXL3-SAGE-4.91bpw \
  --revision f6b8963784254095a54944f2963b2925fcf4b199 --local-dir ~/models/RED-SNOW-5.3-FLASH-EXL3-SAGE-4.91bpw
uvx --from huggingface_hub hf download incoai/GLM-5.3-Flash-DFlash2 \
  --revision bf582e4eacc1810f76656d1811693ff6c6737d2a --local-dir ~/models/GLM-5.3-Flash-DFlash2
```

The drafter is **CC BY-NC-ND 4.0: research and non-commercial use only** ([Licenses](#licenses)). To serve without
it, skip the second download and set `DRAFTS=off`. A plain folder is required: use `--local-dir`, not the HF cache's
`snapshots/` symlinks, which break inside a bind mount and over NFS.

### 2. The link

The ranks exchange activations over the QSFP cable with RoCE (NCCL plus the engine's RDMA all-gather). The start
finds the link itself: on each node it lists the RDMA devices that are up and have an IPv4 address, and pairs those
whose addresses share a /24. A Spark's two rails each get their own subnet, and both are used.

If the link has no addresses yet, give each end one in a private subnet, with MTU 9000. Find the cabled port with
`cat /sys/class/net/enp1s0f*np*/carrier` (1 = cabled), then, for example:

```bash
# on rank 0 (use the cabled netdev's name)
sudo nmcli con add type ethernet ifname enp1s0f1np1 con-name qsfp \
  ipv4.method manual ipv4.addresses 10.100.0.1/24 802-3-ethernet.mtu 9000
# on rank 1
sudo nmcli con add type ethernet ifname enp1s0f1np1 con-name qsfp \
  ipv4.method manual ipv4.addresses 10.100.0.2/24 802-3-ethernet.mtu 9000
```

Check what the start will see with `DRY_RUN=1 ./start_with_env.sh`: it prints a `link:` line with both ends. The
rendezvous port (29741) and the NFS share are not authenticated: keep the link private.

### 3. Share the weights with rank 1 (rank 0, once)

Rank 1 mounts both folders read-only over the link, from inside its container. Export them to rank 1's **link**
address:

```bash
echo "$HOME/models/RED-SNOW-5.3-FLASH-EXL3-SAGE-4.91bpw 10.100.0.2(ro,no_subtree_check,all_squash,anonuid=$(id -u),anongid=$(id -g))" | sudo tee -a /etc/exports
echo "$HOME/models/GLM-5.3-Flash-DFlash2 10.100.0.2(ro,no_subtree_check,all_squash,anonuid=$(id -u),anongid=$(id -g))" | sudo tee -a /etc/exports
sudo exportfs -ra
```

Use your own paths and rank 1's link IP. `anonuid`/`anongid` should be the owner of the files on rank 0 (`id -u`,
`id -g`). If a share is missing or unreadable, the start stops and prints the exact line to add.

### 4. Configure (`start_with_env.sh`)

Edit the top of `start_with_env.sh`. Anything you export in the shell wins over the file, and the file wins over
the defaults in `docker/config.sh`.

| Setting | Default | Meaning |
|---|---|---|
| `WORKER` | (required) | rank 1's ssh target, e.g. `user@spark-b`; `./stop.sh` reads it from this file too |
| `MODEL_DIR` | `$HOME/models/RED-SNOW-5.3-FLASH-EXL3-SAGE-4.91bpw` | the pack folder on rank 0 |
| `DRAFTER_DIR` | `$HOME/models/GLM-5.3-Flash-DFlash2` | the drafter folder on rank 0 |
| `DRAFTS` | `on` | `off`: serial decode, no drafter needed |
| `ACCEPT_DFLASH2_LICENSE` | `yes` | must be `yes` while `DRAFTS=on` (CC BY-NC-ND 4.0) |
| `PORT` | `8888` | the API port on rank 0; rank 1 uses `PORT+1` on localhost |
| `SERVED_NAME` | `RED-SNOW-5.3-Flash` | the model id clients send |
| `PARALLEL`, `CONTEXT` | `2`, `274432` | streams and tokens per stream ([Streams vs context](#streams-vs-context)) |
| `KV_DTYPE` | `fp8` | latent KV cache: `fp8` (e4m3, per-token scales) or `bf16` |
| `MEMORY_RESERVE_GIB` | `6` | memory each rank leaves free |
| `API_KEY` | (empty) | require this bearer key; set one if anything beyond your machines reaches the port |

Rarely needed, in `docker/config.sh`: `NFS_SERVER` (rank 0's address for the share; default its link IP),
`MASTER_PORT` (29741), `READY_S` (seconds to wait for the API, 1200), `LOG_DIR` and `LOG_KEEP`
(`~/.cache/redsnow53/logs`, 10 per rank), and `CONTAINER_NAME`. Every `TF_GLM_*`, `TF_KV_*`, `TF_ROCE_*`,
`TF_HEAT_*`, `TENSORFOLD_*` and `NCCL_*` variable in the shell reaches both ranks. The measured serving path needs
none; the engine's switches are in the fork's
[GLM CUDA docs](https://github.com/justincasey/TensorFold/blob/redsnow-native-v1.1.0/docs/recipes/glm-5.3-flash-cuda.md#red-snow-exl3-mul1).

### 5. Start

```bash
DRY_RUN=1 ./start_with_env.sh      # optional: print every docker command, change nothing
./start_with_env.sh
```

The first start builds the image on rank 0, which takes tens of minutes: CUDA kernels for `sm_121`, xgrammar and
the image codecs. It then copies the ~4 GiB image to rank 1. Later starts skip both and serve in about 4 minutes.

The start goes through these steps:

1. **Checks:** the drafter license, the pack's `config.json` and every shard its index lists, the drafter files, ssh
   to rank 1, and that `PORT` and `PORT+1` are free. A container of this recipe left from an earlier run is stopped
   first. A container with the same name that this recipe did not start makes it refuse.
2. **Image:** builds `redsnow53-tf:<commit>-<Dockerfile hash>` if rank 0 lacks it. If rank 1 has no image with the
   same ID, it copies it with `docker save | ssh docker load`.
3. **Link:** detects the rails on both nodes and prints them.
4. **Weights for rank 1:** creates the NFS volumes `redsnow53-pack` and `redsnow53-drafter` on rank 1, then checks
   that rank 1 can read `config.json` through each.
5. **Launch:** starts rank 1, then rank 0, as `redsnow53-tf` containers labelled `tf.recipe=redsnow53`. Neither
   container has a restart policy.
6. **Ready:** waits for `/health`, then sends one smoke request and prints the API address.

If a rank exits, or rank 1 stops answering ssh while it loads, the start fails at once and prints both ranks' last
40 log lines. The containers stay for inspection; `./stop.sh` removes them.

## Use it

```bash
curl http://<rank0>:8888/v1/chat/completions -H 'Content-Type: application/json' -d '{
  "model": "RED-SNOW-5.3-Flash",
  "messages": [{"role": "user", "content": "Explain what an SSRF vulnerability is."}],
  "max_tokens": 1024
}'
```

```python
from openai import OpenAI
client = OpenAI(base_url="http://<rank0>:8888/v1", api_key="unused")  # or your API_KEY
print(client.chat.completions.create(model="RED-SNOW-5.3-Flash",
      messages=[{"role": "user", "content": "Hello"}]).choices[0].message.content)
```

The model reasons before it answers. The reasoning comes back separately as `reasoning_content`, and it counts
toward `max_tokens`, so leave room for both.

## Operate

```bash
./start_with_env.sh restart                        # stop, then start
./stop.sh                                          # stop both ranks, save their logs, remove the containers
./stop.sh --purge                                  # also remove rank 1's NFS volumes and the images on both nodes
docker logs -f redsnow53-tf                        # rank 0
ssh <rank1> docker logs -f redsnow53-tf            # rank 1
docker ps --filter label=tf.recipe=redsnow53       # (and the same on rank 1)
curl http://127.0.0.1:8888/health
```

- **Stopping:** `./stop.sh` stops rank 0 first, then rank 1. It saves each rank's output to
  `~/.cache/redsnow53/logs/<date>-<time>-rank<N>.log.gz`, keeping the newest 10 per rank. It only touches containers
  labelled `tf.recipe=redsnow53`.
- **Edge cases:** with nothing running it says "nothing to stop" and exits 0. If rank 1 cannot be reached, it fails
  rather than report success, since rank 1 may still hold its GPU.
- **What `--purge` leaves:** the weights on rank 0, the exports, and Docker's shared BuildKit cache. The cache is
  reused by the next build; `docker builder prune --filter id=tensorfold-zig-global` drops it.
- **A new engine commit or Dockerfile change** produces a new image tag, so the next start rebuilds and reships on
  its own.

## Streams vs context

The engine sets aside a fixed number of streams (requests decoding at once), each with a context window.
- **Fixed state:** each stream keeps 244 MiB of fixed state.
- **KV caches:** they come from one pool of 512-row pages. The pool is sized at boot so that every stream can reach
  its full window, and pages are handed out as a stream needs them.
- **Prompt cache:** memory the pool leaves free becomes the prompt cache. It holds earlier prompts, so chat
  follow-ups skip prefill.

The default is 2 streams with a 274,432-token window (67 × 4,096; the model allows 1,048,576). Set `PARALLEL` and
`CONTEXT` in `start_with_env.sh`, or for one start:

```bash
PARALLEL=8 CONTEXT=65536 ./start_with_env.sh restart
```

Measured with this engine commit (bare-metal, 2026-10-31, fp8 KV, 6 GiB reserve per rank). The short TTFT is a
~220-token chat prompt on an idle server.

| Streams | Context per stream | KV page pool | Model per rank | Prompt cache | Short TTFT |
|---|---|---|---|---|---|
| 2 (default) | 274,432 | 1,074 pages (3.56 GiB) | 98.41 GiB | 2.5–2.7 GiB | 0.47 s |
| 4 | 131,072 | 1,028 pages (3.41 GiB) | 98.34 GiB | 2.3 GiB | 0.48 s |
| 8 | 65,536 | 1,032 pages (3.42 GiB) | 98.31 GiB | 1.3 GiB | 0.48 s |

With 2 streams, a third request waits until a stream frees up; requests are not refused. For chat-heavy or
multi-user serving use 4 or 8 streams. At 8 streams, 8 chats started together decode at 98 tok/s in total. Use 2 when single requests need windows past 128K; needle recall
is exact at 244K tokens.

## Performance

The image runs the same engine commit (`ae6404e5`) the upstream project measured. For its numbers (decode, prefill,
TTFT, concurrency, needle recall) see the upstream [Headline numbers](https://github.com/justincasey/RED-SNOW-5.3-Flash-2x-DGX-Spark#headline-numbers) and
[Benchmarks](https://github.com/justincasey/RED-SNOW-5.3-Flash-2x-DGX-Spark#benchmarks).

## How it is put together

| Piece | What |
|---|---|
| Model | GLM-5.3-Flash architecture: 45 layers (3 dense + 42 MoE, 288 experts, top-8), hybrid KDA linear attention and DSA sparse attention, 1M native context |
| Weights | RED-SNOW EXL3 SAGE MixedK, 4.91 bpw, mul1 codebook, per-expert widths, 36 shards, read as downloaded |
| Engine | `tensorfold-native` from `justincasey/TensorFold` `ae6404e5`: TensorFold v1.1.9 plus this project's 8 commits |
| Image | `docker/Dockerfile`: CUDA 13.3.1 devel → `zig build native grammar -Dsm=121` (Zig 0.17.0, xgrammar v0.2.8) → CUDA 13.3.1 runtime + rdma-core/mlx5 + NCCL 2.30.7 + libjpeg-turbo/libwebp |
| Split | TP=2, one rank per Spark, one container each (`--gpus all --network host --ipc=host --device /dev/infiniband`). Rank 0 serves the API; NCCL over RoCE on every rail, plus RDMA all-gathers in decode |
| Weights to rank 1 | read-only NFSv4.2 docker volumes (`nconnect=8`, 1 MiB reads) over the link, mounted at the same container paths as rank 0's bind mounts |
| Decode | DFlash2 chain drafting; verify windows replay CUDA graphs. A drafted reply equals the undrafted one token for token |
| KV cache | DSA latent cache in fp8 (e4m3, fp32 row scale) on 512-row pages the streams share |

| File | Role |
|---|---|
| `start_with_env.sh` | your settings; runs `docker/start.sh` |
| `stop.sh` | runs `docker/stop.sh` |
| `docker/config.sh` | defaults, link detection, each rank's `docker run` arguments |
| `docker/start.sh`, `docker/stop.sh` | the lifecycle above |
| `docker/Dockerfile` | the engine image |
| `docker/build-check.sh` | `bash docker/build-check.sh <image>`: the server runs, accepts every flag the start passes, carries the pinned commit, has NCCL and libibverbs |
| `docker/tests/` | `bash docker/tests/run.sh`: 45 tests of the lifecycle against fake `docker`/`ssh`/`curl`/`ss`; no cluster needed |

The upstream bare-metal launcher (`redsnow.sh`, `native/`, `rexl3/`) is still in the repository and untouched, but
not covered here.

## Troubleshooting

The start and stop scripts print the fix with each error. For the engine, the link and the model, see the upstream
repository [justincasey/RED-SNOW-5.3-Flash-2x-DGX-Spark](https://github.com/justincasey/RED-SNOW-5.3-Flash-2x-DGX-Spark) and its [issues](https://github.com/justincasey/RED-SNOW-5.3-Flash-2x-DGX-Spark/issues).

## Known limits

- The number of streams is fixed at boot. With the default 2, a third request waits for a free stream (it is
  answered correctly, just later).
- A long prompt filling beside decoding streams shares the GPU with them, so its own first token comes later. A cold
  32K prompt takes 19.5 s alone and ~52 s beside 4 decoding chats, while theirs keep coming. `TF_GLM_FILL_LAYERS`
  (default 1) trades the two.
- Kept prompt states (the prompt cache) resume only on 4,096-token boundaries.
- A stalled NFS mount on rank 1 keeps its container running, so the start only gives up after `READY_S`.
- One server per API port: stop other model servers on rank 0 (or change `PORT`) first.

## Credits

**Model**

- [GLM-5.3-Flash](https://huggingface.co/zai-org) by Z.AI (zai-org), MIT License: the base model.
- [RED-SNOW-5.3-FLASH-BF16](https://huggingface.co/Blackfrost-AI/RED-SNOW-5.3-FLASH-BF16) by
  [Blackfrost-AI](https://huggingface.co/Blackfrost-AI), MIT License: the finetune.
  - **The card's conditions:** it asks that the model be used by experienced operators in environments they own or
    are explicitly authorized to assess.
  - **Human control:** a human operator must stay in control of scope, target selection, credentials, tool execution
    and destructive actions.
  - This recipe passes that on: read the card before you deploy.
- [RED-SNOW-5.3-FLASH-EXL3-SAGE-4.91bpw](https://huggingface.co/vcruz305/RED-SNOW-5.3-FLASH-EXL3-SAGE-4.91bpw) by
  [vcruz305](https://huggingface.co/vcruz305) (Victor Cruz), with Blackfrost-AI, MIT License (copied from the BF16
  release, Copyright 2026 Z.AI Co., Ltd.): the quantized pack this recipe serves.
- [GLM-5.3-Flash-DFlash2](https://huggingface.co/incoai/GLM-5.3-Flash-DFlash2) by [Inco AI](https://inco.ai),
  CC BY-NC-ND 4.0: the drafter. Cite as the card asks:

  ```bibtex
  @misc{inco2026dflash2, title={{DFlash 2: Keep Drafting Parallel}}, author={{Inco AI}}, year={2026},
        month={August}, url={https://inco.ai/blog/dflash2/}}
  @inproceedings{chen2026dflash, title={{DFlash: Block Diffusion for Flash Speculative Decoding}},
        author={Chen, Jian and Liang, Yesheng and Liu, Zhijian}, booktitle={ICML}, year={2026}}
  ```

**Engine**

- [TensorFold](https://github.com/ashhart/TensorFold) by Ash Hart and the TensorFold contributors, Apache-2.0
  (code before 0.6.0 also MIT): the engine.
  - The native engine is TensorFold v1.1.9's Zig + CUDA server.
  - It now includes the upstream changes v1.0.0 carried: the first-token handoff (Jonathan Regan-Beasley; Ash Hart)
    and idle ranks sleeping between streams (upstream PR #1053).
- [justincasey/TensorFold](https://github.com/justincasey/TensorFold) tag `redsnow-native-v1.1.0`: this project's
  fork, with the RED-SNOW commits the image builds.
- [vcruz305/TensorFold](https://github.com/vcruz305/TensorFold) `glm53-tp4-spark`: the GLM-5.3 TP=4 CUDA engine by
  drowzeys and fixes by vcruz305.
  - drowzeys' work covers prompt experts, decode linears, concurrency, sequence-parallel prefill and NCCL grouping.
  - The fork carries these commits unchanged, under their original authors.
- [MiaAI-Lab's GLM-5.3-Flash EXL3 TensorFold patch series](https://github.com/MiaAI-Lab/GLM-5.3-Flash-EXL3-2x-DGX-Sparks-TensorFold)
  by MiaAI-Lab and contributors, Apache-2.0. Ported designs:
  - 0010: HC row split.
  - 0012/0039/0014: KDA chunked prefill.
  - 0013: decode rounds and kv_b formats.
  - 0018: DFlash2 noise-aware stop rules.
  - 0033: prefill overlap.
  - 0086: pool scores.
  - 0047 (decode loads) and 0090 (expert launch order), both adapted from
    [Jay Leaton's glm53-tensorfold-spark](https://github.com/jayleaton/glm53-tensorfold-spark) (Apache-2.0).

  Per-file detail is in the fork's `THIRD_PARTY_NOTICES.md`.
- [MiaAI-Lab's GLM-5.3-Flash-EXL3-2x-DGX-Sparks](https://github.com/MiaAI-Lab/GLM-5.3-Flash-EXL3-2x-DGX-Sparks)
  vLLM recipe: the reference for this stack's layout and numbers. No code from it is included.
- [ExLlamaV3](https://github.com/turboderp-org/exllamav3) by turboderp, MIT: the EXL3 format.
  - TensorFold's decoders are separate implementations, checked bit for bit against it.
  - vcruz305's ExLlamaV3 fork was the parity oracle for this port.
- [z-lab/dflash](https://github.com/z-lab/dflash), MIT: the DFlash drafter architecture.

**Docker recipe** (`start_with_env.sh`, `stop.sh`, `docker/`)

- [MiaAI-Lab's GLM-5.3-Flash-1210-DGX-Spark](https://github.com/MiaAI-Lab/GLM-5.3-Flash-1210-DGX-Spark) by
  [Mia's AI Lab](https://huggingface.co/Mia-AiLab) (MiaAI-Lab), Apache-2.0.
  - **Adapted:** `docker/Dockerfile` comes from its `docker/Dockerfile`: the toolchain, codecs, build, NCCL and
    runtime stages, the Zig and codec sha256 pins, and the xgrammar pin.
  - **Changes:** this project's engine fork and commit, no engine patches, no video or dev-tool stages, and NCCL
    pinned to 2.30.7.
  - **Followed, not copied:** the lifecycle follows MiaAI-Lab's recipes, though no other code is taken from them. That
    covers one labelled container per Spark, rank 1 started over ssh, its weights through a read-only NFS docker
    volume, logs saved before a container is removed, and a `start_with_env.sh` entry point.
- The link detection and rank launch in `docker/config.sh` port this repository's `native/cluster.sh` (`fabric()`,
  `start_rank()`, `engine_env()`) unchanged in logic.
- In the image:
  - [Zig](https://ziglang.org) 0.17.0 (MIT) builds the engine.
  - [xgrammar](https://github.com/mlc-ai/xgrammar) v0.2.8 (Apache-2.0, mlc-ai) provides structured output.
  - [libjpeg-turbo](https://libjpeg-turbo.org) 3.1.4.1 (its BSD-style and zlib terms) and
    [libwebp](https://chromium.googlesource.com/webm/libwebp) 1.6.0 (BSD-3-Clause) decode images.
  - [NCCL](https://github.com/NVIDIA/nccl) 2.30.7 (BSD-3-Clause, NVIDIA) comes from the `nvidia-nccl-cu13` wheel.
  - [rdma-core](https://github.com/linux-rdma/rdma-core) (GPL-2.0 or BSD-2-Clause) provides libibverbs and the mlx5
    provider.
  - The base is NVIDIA's [CUDA images](https://hub.docker.com/r/nvidia/cuda) 13.3.1 (devel to build, runtime to run).

**Benchmarks** (the upstream bench tooling still in `bench/`)

- `bench/bench_v1.py`, `bench/longctx_run.py`, `bench/make_prompts.py` and the six prompts in
  `bench/sweep6_prompts.json` are adapted from vcruz305's
  [GLM-5.3-EXL3-DGX-Spark-recipe](https://github.com/vcruz305/GLM-5.3-EXL3-DGX-Spark-recipe) (`ed2f31d`), MIT,
  © 2026 Victor Cruz ([notice](bench/LICENSE-vcruz305)). Each file's header lists the changes.
- [SixCat](https://github.com/vcruz305/sixcat-eval) v0.7.0 by Victor Cruz, MIT.

## Licenses

- **This repository:** the scripts (the Docker recipe included) and documentation are Apache-2.0
  ([LICENSE](LICENSE)). The exceptions are the benchmark files adapted from vcruz305's recipe, which stay MIT
  ([notice](bench/LICENSE-vcruz305)). `docker/Dockerfile` is a modified version of MiaAI-Lab's Apache-2.0
  `docker/Dockerfile`; the changes are listed under [Credits](#credits).
- **The image** `docker/Dockerfile` builds is not part of this repository. It carries:
  - the engine fork: Apache-2.0, with the MIT notice for TensorFold code before 0.6.0, and its notices under
    `/opt/tensorfold/LICENSES/`;
  - xgrammar (Apache-2.0), libjpeg-turbo, libwebp, NCCL and rdma-core, each under its own terms;
  - NVIDIA's CUDA runtime image, under the NVIDIA Deep Learning Container License (`/NGC-DL-CONTAINER-LICENSE`
    inside the image).
- **The model files** are not part of this repository. You download them from Hugging Face under their own licenses:
  - MIT for the RED-SNOW pack and the BF16 release.
  - **CC BY-NC-ND 4.0 for the DFlash2 drafter:** research and non-commercial use only; commercial licensing:
    contact@inco.ai.

  `start_with_env.sh` ships with `ACCEPT_DFLASH2_LICENSE=yes`. Leaving it set means you accept those terms. With
  `DRAFTS=off` the drafter is neither needed nor read.
