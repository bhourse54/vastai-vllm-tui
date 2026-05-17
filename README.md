# Vast.ai Interactive vLLM Deployer

Interactive Bash TUI for renting a Vast.ai GPU, launching a private vLLM OpenAI-compatible endpoint, and exposing it only through a local SSH tunnel.

The first public release is intentionally vLLM-only. GGUF/llama.cpp support is blocked for now so users do not waste paid rentals on incompatible models.

## Features

- Guided model and GPU selection for Vast.ai.
- vLLM OpenAI-compatible API server in `vllm/vllm-openai:latest`.
- Private local endpoint via SSH tunnel, with no public API port.
- Model/GPU compatibility checks for VRAM, CUDA runtime, compute capability, and quantization.
- Conservative model-aware context defaults to avoid common KV-cache failures.
- Generated per-instance manager scripts for logs, tunnel control, stop/start, and destroy.
- Regression tests for deployment generation, GPU/model guards, and known vLLM startup failures.

## Security Model

The deployed API is bound to `127.0.0.1` inside the remote container and forwarded to your machine over SSH:

```text
local 127.0.0.1:11430 -> SSH tunnel -> remote 127.0.0.1:8000
```

No public HTTP API port is opened by this tool.

Generated connection files and instance managers can contain instance IDs, SSH host/port details, and local paths. They are runtime-only files and are ignored by git by default.

## Requirements

- Bash
- `vastai`
- `jq`
- `ssh`
- `ssh-keygen`
- `ssh-keyscan`
- `curl`
- `openssl`
- `bc`
- `lsof`

Install and authenticate the Vast.ai CLI:

```bash
pip install vastai
vastai set api-key <YOUR_VAST_API_KEY>
```

## Quick Start

```bash
git clone <repo-url>
cd <repo>
chmod +x vastai_interactive.sh tests/test_vastai_interactive.sh
./vastai_interactive.sh
```

After a successful deployment, test the API:

```bash
curl http://127.0.0.1:11430/v1/models
```

Use it from an OpenAI-compatible client:

```python
from openai import OpenAI

client = OpenAI(
    base_url="http://127.0.0.1:11430/v1",
    api_key="local",
)
```

## Managing A Deployment

Each successful deployment generates a local manager under `.deployments/`:

`.deployments/` is intentionally gitignored and will not exist in a fresh clone until you run a deployment.

```bash
./.deployments/vastai_manage_<instance_id>.sh status
./.deployments/vastai_manage_<instance_id>.sh logs
./.deployments/vastai_manage_<instance_id>.sh open-tunnel
./.deployments/vastai_manage_<instance_id>.sh stop-model
./.deployments/vastai_manage_<instance_id>.sh stop-instance
./.deployments/vastai_manage_<instance_id>.sh start-instance
./.deployments/vastai_manage_<instance_id>.sh start-model
./.deployments/vastai_manage_<instance_id>.sh destroy
```

You can also source the latest connection file locally:

```bash
source .vastai_connection
"$VASTAI_MANAGE_SCRIPT" status
```

## Billing Safety

Billing starts when Vast.ai rents the instance.

- `stop-model` stops vLLM but does not stop GPU billing.
- `stop-instance` releases the GPU and keeps disk storage, which still has a smaller storage cost.
- `destroy` removes the instance and stops billing completely.

If deployment startup fails after SSH details are available, the tool tries to save the manager before tunnel/model readiness checks so you still have billing-control commands.

## Model And GPU Notes

The catalogue includes curated vLLM-compatible profiles such as Qwen, Qwen2.5-Coder AWQ, Gemma, Mistral, Llama, and DeepSeek variants.

Compatibility guards include:

- AWQ/GPTQ require newer CUDA-capable GPUs.
- FP8 requires FP8-generation GPUs.
- NVFP4/modelopt FP4 requires compatible compute capability.
- Current `vllm/vllm-openai:latest` offers are filtered by CUDA compatibility.
- GGUF models are rejected because this release does not include llama.cpp.

Large context lengths are expensive. A model can fit in VRAM while still failing because the KV cache for the requested context does not fit.

## Qwen3 Thinking Mode

For Qwen3 models, use `/no_think` in prompts when you want shorter, faster direct answers:

```text
/no_think
Answer directly and concisely.
```

If your client supports custom OpenAI request bodies, you can also pass chat template kwargs:

```python
client.chat.completions.create(
    model="Qwen/Qwen3-32B-AWQ",
    messages=[{"role": "user", "content": "Fix this bug. /no_think"}],
    max_tokens=1024,
    extra_body={"chat_template_kwargs": {"enable_thinking": False}},
)
```

## Troubleshooting

Useful checks:

```bash
source .vastai_connection
"$VASTAI_MANAGE_SCRIPT" status
"$VASTAI_MANAGE_SCRIPT" logs
curl http://127.0.0.1:11430/v1/models
```

Common failures:

- `Connection reset by peer`: the SSH tunnel exists, but vLLM is not listening yet or crashed.
- `unsupported display driver / cuda driver combination`: destroy or stop and choose an offer with a newer CUDA-compatible driver.
- `Minimum capability ... Current capability`: selected GPU is too old for the quantization backend.
- KV cache/context errors: lower `--max-model-len` or choose a larger GPU.
- Hugging Face `401`/`403`: accept the model license and provide a valid token.

## Testing

Run local checks before publishing changes:

```bash
bash -n vastai_interactive.sh
bash -n .deployments/vastai_manage_*.sh 2>/dev/null || true
./tests/test_vastai_interactive.sh
```

## Repository Hygiene

Do not commit:

- `.vastai_connection`
- `.deployments/`
- `.vault/`
- `venv/`
- SSH keys
- Vast.ai API keys
- Hugging Face tokens
- `Recycle/`

These are ignored by `.gitignore`. `.deployments/` and `.vastai_connection` are regenerated locally by `vastai_interactive.sh` and should not be copied into git manually.

## Roadmap

- Public vLLM-only release.
- More model profiles and context presets.
- Optional llama.cpp/GGUF backend in a future release.
