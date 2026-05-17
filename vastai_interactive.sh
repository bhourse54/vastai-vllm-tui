#!/usr/bin/env bash
# =============================================================================
# vastai_interactive.sh
#
# Interactive TUI for deploying LLMs on Vast.ai via SSH tunnel.
# Walks you through model selection, GPU offer picking, and deployment.
# After deploy, verifies ALL supported GPU types and warns on issues.
#
# Requirements:
#   vastai CLI   pip install vastai && vastai set api-key <KEY>
#   jq           brew install jq  /  apt install jq
#   ssh, ssh-keygen, ssh-keyscan, curl, openssl, bc, lsof
# =============================================================================

set -euo pipefail

# ── Colours & symbols ─────────────────────────────────────────────────────────
RED='\033[0;31m';  GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BLUE='\033[0;34m';  MAGENTA='\033[0;35m'
BOLD='\033[1m';    DIM='\033[2m';       NC='\033[0m'
CHECK="${GREEN}✔${NC}"; CROSS="${RED}✘${NC}"
WARN_SYM="${YELLOW}⚠${NC}"; ARROW="${CYAN}▶${NC}"; STAR="${YELLOW}★${NC}"

clear_screen()   { printf '\033[2J\033[H'; }
hide_cursor()    { printf '\033[?25l'; }
show_cursor()    { printf '\033[?25h'; }
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  trap show_cursor EXIT INT TERM
fi

hr() { printf "${DIM}"; printf '%0.s─' $(seq 1 70); printf "${NC}\n"; }

banner() {
  clear_screen
  echo -e "${BOLD}${CYAN}"
  echo "  ╔══════════════════════════════════════════════════════════════╗"
  echo "  ║           Vast.ai Interactive Model Deployer                 ║"
  echo "  ║      Secure SSH-Tunnel · vLLM · Zero Public Ports            ║"
  echo "  ╚══════════════════════════════════════════════════════════════╝"
  echo -e "${NC}"
}

section() { echo -e "\n${BOLD}${BLUE}  ▸ $*${NC}"; hr; }
info()    { echo -e "  ${CYAN}ℹ${NC}  $*"; }
success() { echo -e "  ${CHECK} $*"; }
warn()    { echo -e "  ${WARN_SYM} ${YELLOW}$*${NC}"; }
error()   { echo -e "  ${CROSS} ${RED}$*${NC}" >&2; }
label()   { printf "  ${BOLD}%-26s${NC}" "$1"; }

ask() {
  local prompt="$1" default="${2:-}" var
  if [[ -n "$default" ]]; then
    printf "  ${ARROW} ${BOLD}%s${NC} ${DIM}[%s]${NC}: " "$prompt" "$default" >&2
  else
    printf "  ${ARROW} ${BOLD}%s${NC}: " "$prompt" >&2
  fi
  read -r var; echo "${var:-$default}"
}

confirm() {
  local prompt="${1:-Continue?}" default="${2:-y}"
  while true; do
    printf "  ${ARROW} ${BOLD}%s${NC} ${DIM}[%s/%s]${NC}: " \
      "$prompt" \
      "$([[ $default == y ]] && echo 'Y' || echo 'y')" \
      "$([[ $default == n ]] && echo 'N' || echo 'n')"
    read -r ans; ans="${ans:-$default}"
    case "${ans,,}" in y|yes) return 0;; n|no) return 1;; esac
    warn "Please enter y or n."
  done
}

menu() {
  local title="$1"; shift; local opts=("$@")
  echo -e "\n  ${BOLD}${title}${NC}"
  for i in "${!opts[@]}"; do
    printf "    ${DIM}%2d)${NC} %s\n" "$(( i+1 ))" "${opts[$i]}"
  done
  while true; do
    printf "\n  ${ARROW} ${BOLD}Enter number${NC} ${DIM}[1-%d]${NC}: " "${#opts[@]}"
    read -r choice
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#opts[@]} )); then
      MENU_CHOICE=$choice; return
    fi
    warn "Enter a number between 1 and ${#opts[@]}."
  done
}

spinner() {
  local pid=$1 msg="${2:-Working...}"
  local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  local i=0; hide_cursor
  while kill -0 "$pid" 2>/dev/null; do
    printf "\r  ${CYAN}%s${NC} %s " "${frames[$((i % 10))]}" "$msg"
    sleep 0.1; (( i += 1 ))
  done
  printf "\r%-70s\r" " "; show_cursor
}

pause() { printf "\n  ${DIM}Press Enter to continue...${NC}"; read -r; }

# ── GPU catalogue ─────────────────────────────────────────────────────────────
# Format: "tier|name|vram_gb|fp8_native|notes"
declare -a GPU_CATALOGUE=(
  # Tier | Display name            | VRAM  | FP8 native | Notes
  "top|H100 SXM5 80GB             |80 |yes|Fastest inference, NVLink, best for 70B+|H100"
  "top|H100 PCIe 80GB             |80 |yes|Same VRAM as SXM, slower interconnect|H100"
  "top|H200 SXM 141GB             |141|yes|Largest VRAM on Vast.ai, rare|H200"
  "top|A100 SXM4 80GB             |80 |no |Workhorse datacenter card, NVLink|A100"
  "top|A100 PCIe 80GB             |80 |no |Same VRAM, PCIe bus|A100"
  "top|A100 PCIe 40GB             |40 |no |Good value for 30-40B models|A100"
  "top|L40S 48GB                  |48 |yes|Ada Lovelace, FP8 native, good value|L40S"
  "top|A6000 Ada 48GB             |48 |yes|Ada FP8, popular on Vast.ai|A6000"
  "mid|RTX 4090 24GB              |24 |yes|Ada FP8, best consumer card, 1TB/s BW|RTX_4090"
  "mid|RTX 4080 Super 16GB        |16 |yes|Ada FP8, smaller VRAM|RTX_4080"
  "mid|RTX 3090 24GB              |24 |no |No native FP8, older Ampere|RTX_3090"
  "mid|RTX 3090 Ti 24GB           |24 |no |Marginally faster than 3090|RTX_3090"
  "mid|A40 48GB                   |48 |no |Datacenter Ampere, no FP8, good VRAM|A40"
  "mid|A30 24GB                   |24 |no |Ampere, no FP8|A30"
  "mid|V100 SXM2 32GB             |32 |no |Pascal era, no FP8, avoid for vLLM|V100"
  "mid|V100 PCIe 16GB             |16 |no |Old, limited VRAM|V100"
  "old|RTX 3080 10GB              |10 |no |Very limited VRAM, small models only|RTX_3080"
  "old|RTX 3080 Ti 12GB           |12 |no |Small models only|RTX_3080"
  "old|P100 16GB                  |16 |no |Very old, avoid|P100"
  "amd|AMD RX 7900 XTX 24GB       |24 |no |ROCm, vLLM support unstable on Vast.ai|RX_7900"
  "amd|AMD MI250 128GB             |128|no |ROCm, powerful but complex setup|MI250"
  "amd|AMD MI300X 192GB            |192|no |ROCm, most VRAM available, niche|MI300X"
)

# ── Model catalogue ───────────────────────────────────────────────────────────
# Format: "Display name|HF model ID|min VRAM GB|rec GPUs|quant|extra vllm flags"
declare -a MODEL_CATALOGUE=(
  "Qwen3-32B FP8 · coding+general|Qwen/Qwen3-32B-FP8|40|1|fp8|--reasoning-parser qwen3 --enable-auto-tool-choice --tool-call-parser qwen3_coder"
  "Qwen3-32B AWQ · budget 1x4090|Qwen/Qwen3-32B-AWQ|24|1|awq|--reasoning-parser qwen3 --enable-auto-tool-choice --tool-call-parser qwen3_coder"
  "Qwen3-Coder-Next 80B MoE · best coding|Qwen/Qwen3-Coder-Next|80|2||--enable-auto-tool-choice --tool-call-parser qwen3_coder"
  "Qwen3-Coder-30B-A3B FP8 · coding value|Qwen/Qwen3-Coder-30B-A3B-Instruct-FP8|32|1|fp8|--enable-auto-tool-choice --tool-call-parser qwen3_coder"
  "Qwen3-Coder-30B-A3B BF16 · coding quality|Qwen/Qwen3-Coder-30B-A3B-Instruct|64|1||--enable-auto-tool-choice --tool-call-parser qwen3_coder"
  "Qwen3-30B-A3B MoE · fast+efficient|Qwen/Qwen3-30B-A3B|32|1||--reasoning-parser qwen3 --enable-auto-tool-choice --tool-call-parser qwen3_coder"
  "Qwen2.5-Coder-32B AWQ · mature coding|Qwen/Qwen2.5-Coder-32B-Instruct-AWQ|24|1|awq|"
  "Qwen2.5-Coder-14B AWQ · budget coding|Qwen/Qwen2.5-Coder-14B-Instruct-AWQ|16|1|awq|"
  "Qwen2.5-Coder-7B AWQ · lightweight coding|Qwen/Qwen2.5-Coder-7B-Instruct-AWQ|12|1|awq|"
  "Qwen2.5-7B Instruct · safe test model|Qwen/Qwen2.5-7B-Instruct|16|1||"
  "DeepSeek-Coder-V2-Lite · coding MoE|deepseek-ai/DeepSeek-Coder-V2-Lite-Instruct|24|1||--trust-remote-code"
  "Phi-4 · small reasoning+code|microsoft/phi-4|32|1||"
  "Gemma 4 E2B · low-VRAM multimodal|google/gemma-4-E2B-it|16|1||--tool-call-parser gemma4 --reasoning-parser gemma4 --enable-auto-tool-choice --trust-remote-code --max-num-batched-tokens 4096"
  "Gemma 4 E4B · efficient multimodal|google/gemma-4-E4B-it|24|1||--tool-call-parser gemma4 --reasoning-parser gemma4 --enable-auto-tool-choice --trust-remote-code --max-num-batched-tokens 4096"
  "Gemma 4 31B FP8 · multimodal+coding|google/gemma-4-31B-it|40|1|fp8|--tool-call-parser gemma4 --reasoning-parser gemma4 --enable-auto-tool-choice --trust-remote-code --max-num-batched-tokens 4096"
  "Gemma 4 26B-A4B NVFP4 · MoE efficient|nvidia/Gemma-4-26B-A4B-NVFP4|32|1||--tool-call-parser gemma4 --reasoning-parser gemma4 --enable-auto-tool-choice --trust-remote-code --max-num-batched-tokens 4096"
  "Mistral Small 3.2 24B · general|mistralai/Mistral-Small-3.2-24B-Instruct-2506|48|1||"
  "Llama 3.3 70B FP8 · general|meta-llama/Llama-3.3-70B-Instruct-FP8|70|1|fp8|"
  "Llama 3.1 8B Instruct · lightweight gated|meta-llama/Llama-3.1-8B-Instruct|16|1||"
  "Hermes 3 Llama 3.1 8B · open assistant|NousResearch/Hermes-3-Llama-3.1-8B|16|1||"
  "Mistral 7B · lightweight|mistralai/Mistral-7B-Instruct-v0.3|14|1||"
  "Custom model (enter manually)|__custom__|0|1||"
)

# ── Global state ──────────────────────────────────────────────────────────────
VLLM_IMAGE="vllm/vllm-openai:latest"
VLLM_MIN_CUDA="13.0"
INSTANCE_START_WAIT_SECONDS=1200
MODEL_READY_WAIT_SECONDS=600
TUNNEL_OPEN_WAIT_SECONDS=180
WAIT_POLL_SECONDS=10
LOG_CHECK_SECONDS=20
SSH_KEY_PATH="$HOME/.ssh/vastai_deploy_key"
MODEL=""
MODEL_VRAM_MIN=0
MODEL_REC_GPUS=1
MODEL_QUANT=""
MODEL_EXTRA_ARGS=""
HF_TOKEN=""
OFFER_ID=""
OFFER_GPU_NAME=""
OFFER_GPU_MEM=0
OFFER_NUM_GPUS=1
OFFER_PRICE=0
CONTEXT_LEN=32768
DISK_GB=80
LOCAL_PORT=11430
TENSOR_PAR=1
NEW_INSTANCE_ID=""
SSH_HOST=""
SSH_PORT="22"
REMOTE_PORT=8000

gpu_ram_to_gb() {
  local raw="$1"
  raw="${raw%%.*}"
  [[ -z "$raw" || ! "$raw" =~ ^[0-9]+$ ]] && { echo 0; return; }
  if (( raw > 1024 )); then
    echo $(( (raw + 1023) / 1024 ))
  else
    echo "$raw"
  fi
}

normalize_quantization() {
  local quant="${1:-}"
  quant="$(echo "$quant" | xargs | tr '[:upper:]' '[:lower:]')"
  case "$quant" in
    ""|blank|none|null|no) echo "" ;;
    *) echo "$quant" ;;
  esac
}

normalize_gpu_name() {
  local value="$1"
  value="${value^^}"
  value="${value//[^A-Z0-9]/}"
  echo "$value"
}

gpu_catalogue_field() {
  local gpu_name="$1" field="$2"
  local entry tier cname cvram fp8 notes tag
  for entry in "${GPU_CATALOGUE[@]}"; do
    tier=$(  echo "$entry" | cut -d'|' -f1 | xargs)
    cname=$( echo "$entry" | cut -d'|' -f2 | xargs)
    cvram=$( echo "$entry" | cut -d'|' -f3 | xargs)
    fp8=$(   echo "$entry" | cut -d'|' -f4 | xargs)
    notes=$( echo "$entry" | cut -d'|' -f5)
    tag=$(   echo "$entry" | cut -d'|' -f6 | xargs)

    if [[ "$(normalize_gpu_name "$gpu_name")" == *"$(normalize_gpu_name "$tag")"* ]]; then
      case "$field" in
        tier) echo "$tier" ;;
        fp8)  echo "$fp8" ;;
        vram) echo "$cvram" ;;
        name) echo "$cname" ;;
        *)    echo "" ;;
      esac
      return
    fi
  done

  echo "unknown"
}

offer_recommendation_score() {
  local gpu_name="$1" gpu_count="$2" gpu_mem_gb="$3" price="$4" compute_cap="$5"
  local total_vram=$(( gpu_count * gpu_mem_gb ))
  local score
  score=$(echo "$price * 1000" | bc 2>/dev/null | cut -d'.' -f1 || echo 999999)

  (( total_vram < MODEL_VRAM_MIN )) && { echo 999999; return; }
  gpu_compatible_with_model "$compute_cap" || { echo 999999; return; }

  local tier fp8 headroom
  tier=$(gpu_catalogue_field "$gpu_name" tier)
  fp8=$(gpu_catalogue_field "$gpu_name" fp8)
  headroom=$(( total_vram - MODEL_VRAM_MIN ))

  case "$tier" in
    top) score=$(( score - 1000 )) ;;
    mid) score=$(( score + 0 )) ;;
    old) score=$(( score + 50000 )) ;;
    amd) score=$(( score + 100000 )) ;;
    unknown) score=$(( score + 10000 )) ;;
  esac

  [[ "$MODEL_QUANT" == "fp8" && "$fp8" != "yes" ]] && score=$(( score + 75000 ))
  (( headroom < 4 )) && score=$(( score + 25000 ))
  (( gpu_count != MODEL_REC_GPUS )) && score=$(( score + 5000 ))

  echo "$score"
}

model_min_compute_cap() {
  if echo "${MODEL^^}" | grep -Eq 'NVFP4|FP4'; then
    echo 750
    return
  fi

  case "${MODEL_QUANT,,}" in
    awq|gptq) echo 750 ;;
    fp8)      echo 890 ;;
    *)        echo 0 ;;
  esac
}

gpu_compatible_with_model() {
  local compute_cap="${1:-0}"
  compute_cap="${compute_cap%%.*}"
  [[ -z "$compute_cap" || ! "$compute_cap" =~ ^[0-9]+$ ]] && compute_cap=0

  local min_compute
  min_compute=$(model_min_compute_cap)
  (( compute_cap >= min_compute ))
}

recommended_context_len() {
  local gpu_mem_gb="$1"
  local model_upper="${MODEL^^}"

  if [[ "$MODEL" == "Qwen/Qwen3-32B-AWQ" ]]; then
    if (( gpu_mem_gb <= 24 )); then
      echo 1536
    elif (( gpu_mem_gb <= 32 )); then
      echo 8192
    elif (( gpu_mem_gb <= 48 )); then
      echo 16384
    else
      echo 32768
    fi
    return
  fi

  if [[ "$MODEL" == "Qwen/Qwen2.5-Coder-32B-Instruct-AWQ" ]]; then
    if (( gpu_mem_gb <= 24 )); then
      echo 2048
    elif (( gpu_mem_gb <= 32 )); then
      echo 8192
    elif (( gpu_mem_gb <= 48 )); then
      echo 16384
    else
      echo 32768
    fi
    return
  fi

  if [[ "$MODEL" == "Qwen/Qwen3-32B-FP8" ]]; then
    if (( gpu_mem_gb <= 40 )); then
      echo 8192
    elif (( gpu_mem_gb <= 48 )); then
      echo 16384
    else
      echo 32768
    fi
    return
  fi

  if [[ "$MODEL" == *"Qwen3-Coder-30B"* || "$MODEL" == "Qwen/Qwen3-30B-A3B" ]]; then
    if (( gpu_mem_gb <= 32 )); then
      echo 8192
    elif (( gpu_mem_gb <= 48 )); then
      echo 16384
    else
      echo 32768
    fi
    return
  fi

  if [[ "$model_upper" == *"GEMMA-4-31B"* || "$model_upper" == *"GEMMA-4-26B"* ]]; then
    if (( gpu_mem_gb <= 32 )); then
      echo 4096
    elif (( gpu_mem_gb <= 40 )); then
      echo 8192
    elif (( gpu_mem_gb <= 48 )); then
      echo 16384
    else
      echo 32768
    fi
    return
  fi

  if [[ "$MODEL" == "mistralai/Mistral-Small-3.2-24B-Instruct-2506" || "$MODEL" == "deepseek-ai/DeepSeek-Coder-V2-Lite-Instruct" || "$MODEL" == "microsoft/phi-4" ]]; then
    if (( gpu_mem_gb <= 24 )); then
      echo 4096
    elif (( gpu_mem_gb <= 32 )); then
      echo 8192
    elif (( gpu_mem_gb <= 48 )); then
      echo 16384
    else
      echo 32768
    fi
    return
  fi

  if [[ "$MODEL" == "Qwen/Qwen2.5-Coder-14B-Instruct-AWQ" ]]; then
    if (( gpu_mem_gb <= 16 )); then
      echo 8192
    elif (( gpu_mem_gb <= 24 )); then
      echo 16384
    else
      echo 32768
    fi
    return
  fi

  if (( gpu_mem_gb <= 24 )); then
    echo 16384
  else
    echo 32768
  fi
}

build_offer_query() {
  local num_gpus="$1" gpu_filter="${2:-}"
  local vram_per_gpu=$(( (MODEL_VRAM_MIN + num_gpus - 1) / num_gpus ))
  local query="num_gpus=${num_gpus} gpu_ram>=${vram_per_gpu} reliability>0.90 inet_up>200 inet_down>200 cuda_max_good>=${VLLM_MIN_CUDA}"
  local min_compute
  min_compute=$(model_min_compute_cap)
  (( min_compute > 0 )) && query+=" compute_cap>=${min_compute}"
  [[ -n "$gpu_filter" ]] && query+=" gpu_name=${gpu_filter}"
  echo "$query"
}

is_gguf_model_ref() {
  local model_ref="$1"
  local model_upper="${model_ref^^}"

  [[ "$model_upper" == *"GGUF"* ]] && return 0
  [[ "$model_upper" == *".GGUF"* ]] && return 0
  [[ "$model_ref" =~ ^https?://.*\.gguf($|[/?#]) ]] && return 0

  return 1
}

hf_model_has_gguf_files() {
  local model_ref="$1"

  [[ "$model_ref" == http* ]] && return 1
  [[ "$model_ref" != */* ]] && return 1

  local api_url="https://huggingface.co/api/models/${model_ref}"
  local metadata
  metadata=$(curl -fsSL --max-time 12 "$api_url" 2>/dev/null || true)
  [[ -z "$metadata" ]] && return 1

  echo "$metadata" | jq -e '
    ((.tags // []) | map(ascii_downcase) | index("gguf")) != null
    or ((.siblings // []) | any((.rfilename // "") | ascii_downcase | endswith(".gguf")))
  ' >/dev/null 2>&1
}

guard_vllm_model_supported() {
  if is_gguf_model_ref "$MODEL" || hf_model_has_gguf_files "$MODEL"; then
    echo ""
    error "GGUF / llama.cpp model detected: ${MODEL}"
    warn "This TUI currently deploys vLLM models only."
    warn "GGUF models require a llama.cpp/llama-server backend, which is not implemented yet."
    echo ""
    info "Choose a Hugging Face Transformers/vLLM-compatible model instead."
    return 1
  fi

  return 0
}

classify_vllm_log_failure() {
  local log_text="${1:-}"
  local lower
  lower="$(printf '%s' "$log_text" | tr '[:upper:]' '[:lower:]')"

  if [[ "$lower" == *"unsupported display driver / cuda driver combination"* ]] || \
     [[ "$lower" == *"cudagetdevicecount"*"error 803"* ]]; then
    echo "cuda_driver|CUDA driver/runtime mismatch|The host driver is too old for the selected vLLM/PyTorch CUDA runtime.|Destroy or stop this instance and redeploy on an offer with cuda_max_good >= ${VLLM_MIN_CUDA}."
    return 0
  fi

  if [[ "$lower" == *"--quantization blank"* ]] || \
     [[ "$lower" == *"unknown quantization"* ]]; then
    echo "bad_quantization|Invalid quantization flag|vLLM received an invalid quantization value.|Fix the model profile/custom quantization and redeploy."
    return 0
  fi

  if [[ "$lower" == *"quantization method"*"is not supported"* ]] || \
     [[ "$lower" == *"minimum capability"*"current capability"* ]]; then
    echo "quant_gpu|GPU does not support quantization|The selected GPU compute capability is too old for this model quantization.|Destroy or stop this instance and choose a newer compatible GPU."
    return 0
  fi

  if [[ "$lower" == *"max_tokens_per_mm_item"*"max_num_batched_tokens"* ]]; then
    echo "gemma_batching|Multimodal batching limit too low|The model requires a larger max_num_batched_tokens value than vLLM is using.|Add or increase --max-num-batched-tokens, then restart or redeploy."
    return 0
  fi

  if [[ "$lower" == *"kv cache"*"max seq len"* ]] || \
     [[ "$lower" == *"larger than the maximum number of tokens"* ]]; then
    echo "context_too_large|Context length too large|The requested context does not fit in the available KV cache.|Redeploy or restart with a smaller context length or a larger GPU."
    return 0
  fi

  if [[ "$lower" == *"cuda out of memory"* ]] || \
     [[ "$lower" == *"outofmemoryerror"* ]]; then
    echo "oom|CUDA out of memory|The model did not fit in available GPU memory.|Use a larger GPU, smaller context, smaller model, or lower memory utilization."
    return 0
  fi

  if [[ "$lower" == *"gated repo"* ]] || \
     [[ "$lower" == *"repository not found"* ]] || \
     [[ "$lower" == *"401"*"huggingface"* ]] || \
     [[ "$lower" == *"403"*"huggingface"* ]] || \
     [[ "$lower" == *"unauthorized"* ]]; then
    echo "hf_access|Hugging Face access failure|The model download failed because the repo is gated, private, missing, or unauthorized.|Accept the model license and redeploy with a valid HF token."
    return 0
  fi

  return 1
}

fetch_remote_vllm_log_tail() {
  ssh -i "$SSH_KEY_PATH" -p "$SSH_PORT" \
    -o StrictHostKeyChecking=no -o ConnectTimeout=10 \
    -o ServerAliveInterval=30 "root@${SSH_HOST}" \
    "tail -n 220 /tmp/vllm.log 2>/dev/null || true" \
    2>/dev/null || true
}

open_ssh_tunnel_once() {
  ssh -N -f \
    -i "$SSH_KEY_PATH" -p "$SSH_PORT" \
    -L "127.0.0.1:${LOCAL_PORT}:127.0.0.1:${REMOTE_PORT}" \
    -o StrictHostKeyChecking=no \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=6 \
    -o ExitOnForwardFailure=yes \
    -o ConnectTimeout=20 \
    "root@${SSH_HOST}"
}

open_ssh_tunnel_with_retry() {
  info "Opening SSH tunnel ..."
  pkill -f "ssh.*127.0.0.1:${LOCAL_PORT}:127.0.0.1" 2>/dev/null || true
  sleep 1

  local elapsed=0
  while true; do
    if open_ssh_tunnel_once 2>/tmp/vastai_tunnel_error.log; then
      echo ""
      success "Tunnel open: ${BOLD}http://127.0.0.1:${LOCAL_PORT}${NC} → [SSH] → container:${REMOTE_PORT}"
      return 0
    fi

    if (( elapsed >= TUNNEL_OPEN_WAIT_SECONDS )); then
      echo ""
      error "SSH tunnel did not open after ${TUNNEL_OPEN_WAIT_SECONDS}s."
      warn "Last SSH error: $(tail -n 1 /tmp/vastai_tunnel_error.log 2>/dev/null || true)"
      return 1
    fi

    printf "\r  ${CYAN}⟳${NC} SSH not ready yet; retrying tunnel ... ${elapsed}s / ${TUNNEL_OPEN_WAIT_SECONDS}s   "
    sleep "$WAIT_POLL_SECONDS"
    elapsed=$(( elapsed + WAIT_POLL_SECONDS ))
  done
}

handle_tunnel_open_failure() {
  echo ""
  warn "Vast.ai marked the instance running, but SSH/tunnel access is not ready."
  warn "The deployment manager has already been saved, so you can control billing from ./.deployments/."
  echo ""
  echo -e "  ${BOLD}Choose action:${NC}"
  echo -e "    ${DIM}1)${NC} Retry tunnel for another 3 minutes"
  echo -e "    ${DIM}2)${NC} Stop instance and keep disk"
  echo -e "    ${DIM}3)${NC} Destroy instance now"
  echo -e "    ${DIM}4)${NC} Leave running for manual debugging"

  local choice
  while true; do
    printf "  ${ARROW} ${BOLD}Enter number${NC} ${DIM}[1-4]${NC}: "
    read -r choice
    case "$choice" in
      1) return 0 ;;
      2)
        info "Stopping instance ${NEW_INSTANCE_ID} ..."
        vastai stop instance "$NEW_INSTANCE_ID"
        success "Stopped. GPU billing released; disk storage remains."
        exit 1
        ;;
      3)
        info "Destroying instance ${NEW_INSTANCE_ID} ..."
        vastai destroy instance "$NEW_INSTANCE_ID"
        success "Destroyed. Billing stopped completely."
        exit 1
        ;;
      4)
        warn "Leaving instance ${NEW_INSTANCE_ID} running for manual debugging."
        warn "Destroy manually if needed: vastai destroy instance ${NEW_INSTANCE_ID}"
        exit 1
        ;;
    esac
    warn "Enter 1, 2, 3, or 4."
  done
}

handle_fatal_vllm_startup_failure() {
  local classification="$1"
  local code title detail fix
  IFS='|' read -r code title detail fix <<< "$classification"

  echo ""
  error "Fatal vLLM startup failure detected: ${title}"
  warn "$detail"
  info "$fix"
  echo ""
  warn "This instance is unlikely to become healthy without intervention. Billing may continue while it is running."
  echo ""
  echo -e "  ${BOLD}Choose action:${NC}"
  echo -e "    ${DIM}1)${NC} Destroy instance now (recommended for doomed rentals)"
  echo -e "    ${DIM}2)${NC} Stop instance and keep disk"
  echo -e "    ${DIM}3)${NC} Leave running for manual debugging"

  local choice
  while true; do
    printf "  ${ARROW} ${BOLD}Enter number${NC} ${DIM}[1-3]${NC}: "
    read -r choice
    case "$choice" in
      1)
        info "Destroying instance ${NEW_INSTANCE_ID} ..."
        vastai destroy instance "$NEW_INSTANCE_ID"
        success "Destroyed. Billing stopped completely."
        exit 1
        ;;
      2)
        info "Stopping instance ${NEW_INSTANCE_ID} ..."
        vastai stop instance "$NEW_INSTANCE_ID"
        success "Stopped. GPU billing released; disk storage remains."
        exit 1
        ;;
      3)
        warn "Leaving instance ${NEW_INSTANCE_ID} running for manual debugging."
        warn "Destroy manually if needed: vastai destroy instance ${NEW_INSTANCE_ID}"
        exit 1
        ;;
    esac
    warn "Enter 1, 2, or 3."
  done
}

handle_vllm_readiness_timeout() {
  echo ""
  warn "vLLM is not responding after 10 minutes. It may still be downloading, or startup may be stuck without a known fatal log pattern."
  info "Inspect logs: ./.deployments/vastai_manage_${NEW_INSTANCE_ID}.sh logs"
  echo ""

  if confirm "Keep waiting another 10 minutes?" "y"; then
    return 0
  fi

  echo ""
  warn "Deployment is not complete until the local API responds. Billing may continue while the instance is running."
  echo ""
  echo -e "  ${BOLD}Choose action:${NC}"
  echo -e "    ${DIM}1)${NC} Destroy instance now"
  echo -e "    ${DIM}2)${NC} Stop instance and keep disk"
  echo -e "    ${DIM}3)${NC} Leave running for manual debugging"

  local choice
  while true; do
    printf "  ${ARROW} ${BOLD}Enter number${NC} ${DIM}[1-3]${NC}: "
    read -r choice
    case "$choice" in
      1)
        info "Destroying instance ${NEW_INSTANCE_ID} ..."
        vastai destroy instance "$NEW_INSTANCE_ID"
        success "Destroyed. Billing stopped completely."
        exit 1
        ;;
      2)
        info "Stopping instance ${NEW_INSTANCE_ID} ..."
        vastai stop instance "$NEW_INSTANCE_ID"
        success "Stopped. GPU billing released; disk storage remains."
        exit 1
        ;;
      3)
        warn "Leaving instance ${NEW_INSTANCE_ID} running for manual debugging."
        warn "Deployment is not marked complete because the API did not respond."
        exit 1
        ;;
    esac
    warn "Enter 1, 2, or 3."
  done
}

# ── Step 1: Dependency check ──────────────────────────────────────────────────
check_deps() {
  section "Step 1 of 7 · Checking Dependencies"
  local all_ok=true
  for cmd in vastai jq ssh ssh-keygen ssh-keyscan curl openssl bc lsof; do
    label "$cmd"
    if command -v "$cmd" &>/dev/null; then echo -e "$CHECK"
    else
      echo -e "$CROSS ${RED}not found${NC}"
      case "$cmd" in
        vastai) info "pip install vastai && vastai set api-key <KEY>" ;;
        jq)     info "brew install jq  OR  apt install jq" ;;
        bc)     info "brew install bc  OR  apt install bc" ;;
        lsof)   info "brew install lsof  OR  apt install lsof" ;;
      esac
      all_ok=false
    fi
  done
  [[ "$all_ok" == "false" ]] && { echo; error "Fix missing dependencies first."; exit 1; }

  label "vastai auth"
  if vastai show user --raw 2>/dev/null | jq -e '.email' >/dev/null 2>&1; then
    local email; email=$(vastai show user --raw 2>/dev/null | jq -r '.email')
    echo -e "$CHECK ${DIM}${email}${NC}"
  else
    echo -e "$CROSS ${RED}not authenticated${NC}"
    info "vastai set api-key <YOUR_KEY>"
    exit 1
  fi
}

# ── Step 2: SSH key ───────────────────────────────────────────────────────────
ssh_key_already_registered() {
  local registered_keys="$1" pub_key="$2" pub_path="$3"

  echo "$registered_keys" | grep -Fq "$pub_key" && return 0
  echo "$registered_keys" | grep -Fq "$pub_path" && return 0
  echo "$registered_keys" | grep -Fq "$(basename "$pub_path")" && return 0

  return 1
}

setup_ssh_key() {
  section "Step 2 of 7 · SSH Keypair"
  label "Key path"; echo "$SSH_KEY_PATH"
  if [[ ! -f "$SSH_KEY_PATH" ]]; then
    info "Generating Ed25519 keypair ..."
    ssh-keygen -t ed25519 -N "" -f "$SSH_KEY_PATH" \
      -C "vastai-deploy-$(date +%Y%m%d)" >/dev/null
    success "Created: $SSH_KEY_PATH"
  else
    success "Exists: $SSH_KEY_PATH"
  fi
  chmod 600 "$SSH_KEY_PATH"

  if [[ ! -f "${SSH_KEY_PATH}.pub" ]]; then
    info "Rebuilding missing public key ..."
    ssh-keygen -y -f "$SSH_KEY_PATH" > "${SSH_KEY_PATH}.pub"
  fi

  info "Registering SSH public key with Vast.ai ..."
  local pub_key registered_keys
  pub_key=$(<"${SSH_KEY_PATH}.pub")
  registered_keys=$(vastai show ssh-keys --raw 2>/dev/null || echo "[]")
  if ssh_key_already_registered "$registered_keys" "$pub_key" "${SSH_KEY_PATH}.pub"; then
    success "SSH key already registered on Vast.ai."
  else
    local create_out
    if create_out=$(vastai create ssh-key "${SSH_KEY_PATH}.pub" -y 2>&1); then
      success "SSH key registered on Vast.ai."
    elif echo "$create_out" | grep -qi "already exists"; then
      success "SSH key already registered on Vast.ai."
    else
      error "Failed to register SSH key with Vast.ai."
      echo "$create_out" >&2
      exit 1
    fi
  fi
}

attach_ssh_key_to_instance() {
  local instance_id="$1"

  info "Attaching SSH key to instance ..."
  for i in 1 2 3 4 5; do
    if vastai attach ssh "$instance_id" "${SSH_KEY_PATH}.pub" >/dev/null 2>&1; then
      success "SSH key attached."
      return 0
    fi
    sleep 5
  done

  error "Could not attach SSH key to instance ${instance_id}."
  warn "The instance may reject SSH with: Permission denied (publickey)."
  warn "To avoid billing, destroy it with: vastai destroy instance ${instance_id}"
  return 1
}

# ── Step 3: Model selection ───────────────────────────────────────────────────
print_model_summary() {
  echo ""
  success "Model: ${BOLD}$MODEL${NC}"
  info "Min VRAM: ${MODEL_VRAM_MIN}GB"
  info "Recommended GPUs: ${MODEL_REC_GPUS}"
  if [[ -n "$MODEL_QUANT" ]]; then
    info "Quant: $MODEL_QUANT"
  fi
  if [[ -n "$MODEL_EXTRA_ARGS" ]]; then
    info "Flags: $MODEL_EXTRA_ARGS"
  fi
  return 0
}

select_model() {
  section "Step 3 of 7 · Model Selection"
  local names=()
  for e in "${MODEL_CATALOGUE[@]}"; do names+=("$(echo "$e" | cut -d'|' -f1)"); done
  menu "Choose a model:" "${names[@]}"
  local sel="${MODEL_CATALOGUE[$(( MENU_CHOICE - 1 ))]}"
  MODEL=$(          echo "$sel" | cut -d'|' -f2)
  MODEL_VRAM_MIN=$( echo "$sel" | cut -d'|' -f3)
  MODEL_REC_GPUS=$( echo "$sel" | cut -d'|' -f4)
  MODEL_QUANT=$(    echo "$sel" | cut -d'|' -f5)
  MODEL_QUANT=$(normalize_quantization "$MODEL_QUANT")
  MODEL_EXTRA_ARGS=$(echo "$sel" | cut -d'|' -f6)

  if [[ "$MODEL" == "__custom__" ]]; then
    echo ""
    MODEL=$(         ask "HuggingFace model ID")
    MODEL_VRAM_MIN=$(ask "Minimum VRAM required (GB)" "24")
    MODEL_REC_GPUS=$(ask "Recommended GPU count" "1")
    MODEL_QUANT=$(normalize_quantization "$(ask "Quantization: fp8 / awq / gptq / blank" "")")
    MODEL_EXTRA_ARGS=$(ask "Extra vLLM flags (or blank)" "")
  fi

  if ! guard_vllm_model_supported; then
    confirm "Choose another model?" "y" && { select_model; return; }
    error "Aborted. GGUF is not supported by the vLLM backend yet."
    exit 1
  fi

  if echo "$MODEL" | grep -qi "google/gemma\|meta-llama"; then
    echo ""
    warn "This model is gated on HuggingFace."
    warn "Accept the license at: https://huggingface.co/$MODEL"
    HF_TOKEN=$(ask "HuggingFace token (hf_...)" "")
    [[ -z "$HF_TOKEN" ]] && warn "No token — download will fail for private/gated models."
  fi

  print_model_summary
}

# ── Step 4: GPU offer selection ───────────────────────────────────────────────
select_gpu_offer() {
  section "Step 4 of 7 · GPU Selection"
  echo -e "  ${DIM}Model needs at least ${MODEL_VRAM_MIN}GB total VRAM.${NC}\n"

  local num_gpus
  num_gpus=$(ask "Number of GPUs to rent" "$MODEL_REC_GPUS")
  OFFER_NUM_GPUS="$num_gpus"

  local gpu_filter
  gpu_filter=$(ask "Filter by GPU name? (A100 / H100 / RTX_4090 / blank for any)" "")

  local query
  query=$(build_offer_query "$num_gpus" "$gpu_filter")

  info "Fetching live offers ..."
  (vastai search offers "$query" --raw 2>/dev/null > /tmp/vastai_offers.json) &
  spinner $! "Querying Vast.ai marketplace ..."
  local raw; raw=$(cat /tmp/vastai_offers.json 2>/dev/null || echo "[]")

  if [[ -z "$raw" || "$raw" == "[]" ]]; then
    error "No offers found. Try: fewer GPUs, lower VRAM, or remove GPU name filter."
    confirm "Try again?" && { select_gpu_offer; return; }
    exit 1
  fi

  local sorted
  sorted=$(echo "$raw" | jq -r '
    sort_by(.dph_total) | .[:20] | to_entries[] |
    [ .key,
      .value.id,
      (.value.num_gpus | tostring),
      .value.gpu_name,
      (.value.gpu_ram    | tostring),
      (.value.dph_total  | tostring),
      ((.value.reliability2 // .value.reliability // 0) | tostring),
      (.value.inet_up    | tostring),
      (.value.cuda_max_good // "?" | tostring),
      (.value.compute_cap // 0 | tostring),
      (.value.country // .value.geolocation // .value.location // "?" | tostring)
    ] | @tsv' 2>/dev/null)

  if [[ -z "$sorted" ]]; then
    error "Failed to parse offers."; exit 1
  fi

  # Find recommended (compatible GPU class, enough headroom, then price)
  local best_idx=0 best_score=999999 idx=0
  while IFS=$'\t' read -r _ _ ng gname gmem price _ _ _ compute _; do
    local gmem_gb; gmem_gb=$(gpu_ram_to_gb "$gmem")
    local score; score=$(offer_recommendation_score "$gname" "$ng" "$gmem_gb" "$price" "$compute")
    (( score < best_score )) && { best_score=$score; best_idx=$idx; }
    (( idx += 1 ))
  done <<< "$sorted"

  # Render table
  echo ""
  printf "  ${BOLD}%-4s %-4s %-22s %-7s %-10s %-7s %-5s %-5s %-5s %-14s${NC}\n" \
    "#" "GPUs" "Model" "VRAM" "Total" "\$/hr" "Rely" "CUDA" "CC" "Country"
  hr

  local line=0
  local offer_ids=()
  while IFS=$'\t' read -r _ id ng gname gmem price rel _ cuda compute country; do
    local gmem_gb; gmem_gb=$(gpu_ram_to_gb "$gmem")
    local tv=$(( ng * gmem_gb ))
    local fits_sym
    if (( tv >= MODEL_VRAM_MIN )) && gpu_compatible_with_model "$compute"; then
      fits_sym="${GREEN}✔${NC}"
    else
      fits_sym="${RED}✘${NC}"
    fi
    local dim_row; [[ "$fits_sym" == *"✘"* ]] && dim_row="${DIM}" || dim_row=""
    offer_ids+=("$id")

    if (( line == best_idx )); then
      printf "  ${YELLOW}${BOLD}%2d${NC} ${STAR} ${BOLD}%-3s  %-22s %-7s %-10s %-7s %-5s %-5s %-5s %-14s${NC} %b\n" \
        "$(( line+1 ))" "${ng}x" "$(echo "$gname" | cut -c1-22)" \
        "${gmem_gb}GB" "${tv}GB" "\$$(printf '%.3f' "$price")" \
        "$(printf '%.0f' "$(echo "$rel * 100" | bc 2>/dev/null || echo 0)")%" \
        "$cuda" "$compute" "$(echo "$country" | cut -c1-14)" "$fits_sym"
      printf "  ${YELLOW}       ★ RECOMMENDED for %s${NC}\n" "$(echo "$MODEL" | rev | cut -d'/' -f1 | rev)"
    else
      printf "  ${dim_row}%2d   %-3s  %-22s %-7s %-10s %-7s %-5s %-5s %-5s %-14s${NC} %b\n" \
        "$(( line+1 ))" "${ng}x" "$(echo "$gname" | cut -c1-22)" \
        "${gmem_gb}GB" "${tv}GB" "\$$(printf '%.3f' "$price")" \
        "$(printf '%.0f' "$(echo "$rel * 100" | bc 2>/dev/null || echo 0)")%" \
        "$cuda" "$compute" "$(echo "$country" | cut -c1-14)" "$fits_sym"
    fi
    (( line += 1 ))
  done <<< "$sorted"

  hr
  echo -e "  ${DIM}✔ compatible   ✘ likely OOM or unsupported quantization   CC=compute capability   ★ best match${NC}"

  # Multi-GPU advisory
  if (( num_gpus > 1 )); then
    echo ""
    warn "Multi-GPU note: tensor-parallel over PCIe adds ~10-20% per-token latency."
    warn "A single larger card is faster if available at similar cost."
  fi

  echo ""
  local choice
  while true; do
    printf "  ${ARROW} ${BOLD}Pick a number${NC} ${DIM}[1-${#offer_ids[@]}, 0=search again]${NC}: "
    read -r choice
    [[ "$choice" == "0" ]] && { select_gpu_offer; return; }
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#offer_ids[@]} )); then break; fi
    warn "Enter 1-${#offer_ids[@]} or 0 to search again."
  done

  local row; row=$(echo "$sorted" | sed -n "${choice}p")
  OFFER_ID=$(       echo "$row" | cut -f2)
  OFFER_NUM_GPUS=$( echo "$row" | cut -f3)
  OFFER_GPU_NAME=$( echo "$row" | cut -f4)
  OFFER_GPU_MEM=$(gpu_ram_to_gb "$(echo "$row" | cut -f5)")
  OFFER_PRICE=$(    echo "$row" | cut -f6)
  local offer_compute; offer_compute=$(echo "$row" | cut -f10)
  TENSOR_PAR="$OFFER_NUM_GPUS"

  local tv=$(( OFFER_NUM_GPUS * OFFER_GPU_MEM ))
  echo ""
  success "Selected: ${BOLD}${OFFER_NUM_GPUS}x ${OFFER_GPU_NAME}${NC} (${tv}GB) @ \$${OFFER_PRICE}/hr"

  if (( tv < MODEL_VRAM_MIN )); then
    echo ""
    warn "${BOLD}VRAM WARNING:${NC}${YELLOW} ${tv}GB selected but model needs ${MODEL_VRAM_MIN}GB."
    warn "Model will likely OOM. Consider a different GPU or quantization."
    confirm "Continue anyway?" || { select_gpu_offer; return; }
  fi

  if ! gpu_compatible_with_model "$offer_compute"; then
    local min_compute
    min_compute=$(model_min_compute_cap)
    echo ""
    warn "${BOLD}GPU COMPATIBILITY WARNING:${NC}${YELLOW} ${MODEL_QUANT} requires compute capability >= ${min_compute}, but ${OFFER_GPU_NAME} is ${offer_compute}."
    warn "vLLM will fail during startup. Choose a newer GPU."
    select_gpu_offer
    return
  fi
}

# ── Step 5: Configure ─────────────────────────────────────────────────────────
configure_options() {
  section "Step 5 of 7 · Configuration"
  echo -e "  ${DIM}Press Enter to accept defaults shown in brackets.${NC}\n"

  local context_default
  context_default=$(recommended_context_len "$OFFER_GPU_MEM")
  if (( context_default <= 2048 )); then
    warn "This is a tight-fit deployment. Context is reduced to avoid KV-cache startup failure."
    warn "Use a larger GPU if you need long agent history or large documents."
  fi
  CONTEXT_LEN=$(ask "Context length (tokens)" "$context_default")
  DISK_GB=$(ask "Disk space (GB)" "80")
  LOCAL_PORT=$(ask "Local tunnel port" "11430")

  if lsof -i ":${LOCAL_PORT}" >/dev/null 2>&1; then
    warn "Port ${LOCAL_PORT} already in use locally."
    LOCAL_PORT=$(ask "Choose a different port" "11431")
  fi

  local extra
  extra=$(ask "Additional vLLM flags (Enter to use defaults)" "$MODEL_EXTRA_ARGS")
  MODEL_EXTRA_ARGS="$extra"

  success "Configuration saved."
}

# ── Step 6: Confirm ───────────────────────────────────────────────────────────
confirm_deploy() {
  section "Step 6 of 7 · Deployment Summary"
  local tv=$(( OFFER_NUM_GPUS * OFFER_GPU_MEM ))
  echo ""
  label "Model";            echo -e "${BOLD}$MODEL${NC}"
  label "Backend";          echo "vLLM"
  label "GPU";              echo -e "${BOLD}${OFFER_NUM_GPUS}x ${OFFER_GPU_NAME}${NC} (${tv}GB total)"
  label "Tensor parallel";  echo "$TENSOR_PAR"
  label "Context length";   echo "${CONTEXT_LEN} tokens"
  [[ -n "$MODEL_QUANT"   ]] && { label "Quantization"; echo "$MODEL_QUANT"; }
  label "Extra vLLM flags"; echo "${MODEL_EXTRA_ARGS:-none}"
  label "Disk";             echo "${DISK_GB}GB"
  label "Local API URL";    echo "http://127.0.0.1:${LOCAL_PORT}"
  label "Cost";             echo -e "${YELLOW}\$${OFFER_PRICE}/hr${NC}"
  label "Public ports";     echo -e "${GREEN}NONE — SSH tunnel only${NC}"
  echo ""
  hr
  echo -e "  ${DIM}Billing starts the moment the instance is rented.${NC}"
  echo -e "  ${DIM}After deploy, use the generated manager in ./.deployments/ to pause or destroy the instance.${NC}"
  echo ""
  confirm "Deploy now?" || { info "Aborted."; exit 0; }
}

# ── Step 7: Deploy + GPU catalogue verification ───────────────────────────────
deploy() {
  section "Step 7 of 7 · Deploying"

  # Build vLLM command
  local vllm_flags="--model ${MODEL}"
  vllm_flags+=" --host 127.0.0.1 --port ${REMOTE_PORT}"
  vllm_flags+=" --tensor-parallel-size ${TENSOR_PAR}"
  vllm_flags+=" --max-model-len ${CONTEXT_LEN}"
  vllm_flags+=" --gpu-memory-utilization 0.92"
  [[ -n "$MODEL_QUANT"      ]] && vllm_flags+=" --quantization ${MODEL_QUANT}"
  [[ -n "$MODEL_EXTRA_ARGS" ]] && vllm_flags+=" ${MODEL_EXTRA_ARGS}"
  local hf_export=""
  [[ -n "$HF_TOKEN" ]] && hf_export="export HF_TOKEN='${HF_TOKEN}'"

  local onstart="#!/bin/bash
set -e
${hf_export}
echo '[vastai] GPUs detected:'
nvidia-smi --query-gpu=index,name,memory.total --format=csv,noheader
echo '[vastai] Starting vLLM ...'
PYTHON_BIN=\$(command -v python3 || command -v python)
\${PYTHON_BIN} -m vllm.entrypoints.openai.api_server ${vllm_flags} >> /tmp/vllm.log 2>&1"

  local create_flags=(--image "$VLLM_IMAGE" --disk "$DISK_GB"
                      --onstart-cmd "$onstart" --ssh --cancel-unavail --raw)
  [[ "$OFFER_NUM_GPUS" -gt 1 ]] && create_flags+=(--num-gpus "$OFFER_NUM_GPUS")

  info "Renting instance ..."
  local resp; resp=$(vastai create instance "$OFFER_ID" "${create_flags[@]}" 2>/dev/null)
  NEW_INSTANCE_ID=$(echo "$resp" | jq -r '.new_contract // .id // empty')
  [[ -z "$NEW_INSTANCE_ID" || "$NEW_INSTANCE_ID" == "null" ]] && {
    error "Failed to rent. Response: $resp"; exit 1; }
  success "Rented: ${BOLD}$NEW_INSTANCE_ID${NC}"

  attach_ssh_key_to_instance "$NEW_INSTANCE_ID" || exit 1

  # Wait for running
  info "Waiting for instance to start ..."
  local elapsed=0
  while true; do
    local st; st=$(vastai show instance "$NEW_INSTANCE_ID" --raw 2>/dev/null \
                   | jq -r '.actual_status // .status // "unknown"')
    [[ "$st" == "running" ]] && { echo ""; success "Instance running."; break; }
    if (( elapsed >= INSTANCE_START_WAIT_SECONDS )); then
      echo ""
      error "Timeout. Instance is still '${st}'."
      warn "Vast.ai can stay in loading while pulling the Docker image or waiting for host capacity."
      info "Current status: vastai show instance $NEW_INSTANCE_ID"
      echo ""

      if confirm "Keep waiting another 20 minutes?" "n"; then
        elapsed=0
        continue
      fi

      if confirm "Destroy this stuck instance now to stop billing?" "y"; then
        info "Destroying instance ${NEW_INSTANCE_ID} ..."
        vastai destroy instance "$NEW_INSTANCE_ID"
        success "Destroyed. Billing stopped. Choose another offer and redeploy."
        exit 1
      fi

      warn "Leaving instance ${NEW_INSTANCE_ID} rented. You may still be billed."
      warn "Destroy manually if needed: vastai destroy instance ${NEW_INSTANCE_ID}"
      exit 1
    fi
    printf "\r  ${CYAN}⟳${NC} Status: ${YELLOW}${st}${NC} ... ${elapsed}s / ${INSTANCE_START_WAIT_SECONDS}s   "
    sleep "$WAIT_POLL_SECONDS"; elapsed=$(( elapsed + WAIT_POLL_SECONDS ))
  done

  # SSH details
  local ij; ij=$(vastai show instance "$NEW_INSTANCE_ID" --raw)
  SSH_HOST=$(echo "$ij" | jq -r '.ssh_host // .public_ipaddr // empty')
  SSH_PORT=$(echo "$ij" | jq -r '.ssh_port // 22')
  [[ -z "$SSH_HOST" || "$SSH_HOST" == "null" ]] && { error "No SSH host in metadata."; exit 1; }
  success "SSH: ${SSH_HOST}:${SSH_PORT}"

  # Register host key
  info "Registering SSH host key ..."
  for i in 1 2 3 4 5; do
    ssh-keyscan -p "$SSH_PORT" -H "$SSH_HOST" \
      >> "$HOME/.ssh/known_hosts" 2>/dev/null && break
    sleep 8
  done
  success "Host key registered."

  # Save the manager before SSH/tunnel/model readiness checks so failed startups still have billing controls.
  save_connection "$vllm_flags"

  while ! open_ssh_tunnel_with_retry; do
    handle_tunnel_open_failure
  done

  # ── GPU catalogue verification ─────────────────────────────────────────────
  verify_gpu_catalogue

  # Wait for model
  info "Waiting for vLLM to load model (downloading + GPU init) ..."
  local mel=0
  local last_log_check=$(( -LOG_CHECK_SECONDS ))
  until curl -sf --max-time 5 "http://127.0.0.1:${LOCAL_PORT}/v1/models" -o /dev/null 2>/dev/null; do
    if (( mel - last_log_check >= LOG_CHECK_SECONDS )); then
      last_log_check="$mel"
      local log_tail classification
      log_tail=$(fetch_remote_vllm_log_tail)
      if classification=$(classify_vllm_log_failure "$log_tail"); then
        handle_fatal_vllm_startup_failure "$classification"
      fi
    fi
    if (( mel >= MODEL_READY_WAIT_SECONDS )); then
      if handle_vllm_readiness_timeout; then
        mel=0
        last_log_check=$(( -LOG_CHECK_SECONDS ))
        continue
      fi
    fi
    printf "\r  ${CYAN}⟳${NC} Waiting for vLLM ... ${mel}s / ${MODEL_READY_WAIT_SECONDS}s   "
    sleep "$WAIT_POLL_SECONDS"; mel=$(( mel + WAIT_POLL_SECONDS ))
  done
  echo ""
  [[ $mel -lt MODEL_READY_WAIT_SECONDS ]] && success "Model is responding!"

  save_connection "$vllm_flags"
}

# ── GPU catalogue verification (post-deploy) ──────────────────────────────────
verify_gpu_catalogue() {
  echo ""
  echo -e "  ${BOLD}${BLUE}── GPU Catalogue Verification${NC}"
  hr
  echo -e "  ${DIM}Checking your rented GPU against all known GPU types ...${NC}\n"
  sleep 3

  local detected_raw=""
  detected_raw=$(ssh -i "$SSH_KEY_PATH" -p "$SSH_PORT" \
    -o StrictHostKeyChecking=no -o ConnectTimeout=15 \
    "root@${SSH_HOST}" \
    "nvidia-smi --query-gpu=index,name,memory.total,memory.free,driver_version --format=csv,noheader 2>/dev/null" \
    2>/dev/null || echo "UNREACHABLE")

  # ── Could not reach nvidia-smi ─────────────────────────────────────────────
  if [[ "$detected_raw" == "UNREACHABLE" || -z "$detected_raw" ]]; then
    echo ""
    echo -e "  ${RED}${BOLD}╔══════════════════════════════════════════════════════════╗${NC}"
    echo -e "  ${RED}${BOLD}║  ⚠  GPU VERIFICATION FAILED                              ║${NC}"
    echo -e "  ${RED}${BOLD}╚══════════════════════════════════════════════════════════╝${NC}"
    echo ""
    error "Could not connect to nvidia-smi on the instance."
    echo ""
    echo -e "  ${BOLD}Possible causes:${NC}"
    echo -e "  ${DIM}1.${NC} Instance is still initializing — try again in 30s"
    echo -e "  ${DIM}2.${NC} SSH is up but Docker container hasn't started yet"
    echo -e "  ${DIM}3.${NC} GPU driver not installed in the Docker image"
    echo -e "  ${DIM}4.${NC} The listed VRAM may be incorrect (common on Vast.ai)"
    echo ""
    warn "To verify manually once the instance is ready, use the generated manager shell command in ./.deployments/."
    echo -e "  ${DIM}\$${NC} nvidia-smi --query-gpu=name,memory.total --format=csv"
    echo ""
    warn "To destroy this instance and stop billing:"
    echo -e "  ${YELLOW}${BOLD}  vastai destroy instance ${NEW_INSTANCE_ID}${NC}"
    echo ""
    pause
    return
  fi

  # ── Parse detected GPUs ────────────────────────────────────────────────────
  local detected_count=0
  local detected_names=()
  local detected_vrams=()
  local detected_frees=()
  local detected_drivers=()

  while IFS=',' read -r idx name vram_total vram_free driver; do
    name=$(echo "$name" | xargs)
    vram_total=$(echo "$vram_total" | xargs | sed 's/ MiB//')
    vram_free=$( echo "$vram_free"  | xargs | sed 's/ MiB//')
    driver=$(echo "$driver" | xargs)
    detected_names+=("$name")
    detected_vrams+=("$vram_total")
    detected_frees+=("$vram_free")
    detected_drivers+=("$driver")
    (( detected_count += 1 ))
  done <<< "$detected_raw"

  local total_vram_mib=0
  for v in "${detected_vrams[@]:-}"; do total_vram_mib=$(( total_vram_mib + v )); done
  local total_vram_gb=$(( total_vram_mib / 1024 ))
  local first_name="${detected_names[0]:-unknown}"

  # ── Print detected hardware ────────────────────────────────────────────────
  echo -e "  ${BOLD}Hardware detected inside instance:${NC}\n"
  for (( i=0; i<detected_count; i++ )); do
    local vgb=$(( detected_vrams[$i] / 1024 ))
    local fgb=$(( detected_frees[$i]  / 1024 ))
    printf "    ${GREEN}GPU %d${NC}  %-38s  ${BOLD}%dGB${NC} total  %dGB free  driver %s\n" \
      "$i" "${detected_names[$i]}" "$vgb" "$fgb" "${detected_drivers[$i]}"
  done
  echo ""
  printf "    ${BOLD}Total VRAM: %dGB across %d GPU(s)${NC}\n" "$total_vram_gb" "$detected_count"
  echo ""
  hr

  # ── Match against catalogue ────────────────────────────────────────────────
  local issues=()
  local matched_tier="unknown"
  local matched_fp8="unknown"
  local matched_notes=""

  for entry in "${GPU_CATALOGUE[@]}"; do
    local tier;  tier=$(  echo "$entry" | cut -d'|' -f1)
    local cname; cname=$( echo "$entry" | cut -d'|' -f2 | xargs)
    local cvram; cvram=$( echo "$entry" | cut -d'|' -f3 | xargs)
    local fp8;   fp8=$(   echo "$entry" | cut -d'|' -f4 | xargs)
    local notes; notes=$( echo "$entry" | cut -d'|' -f5)
    local tag;   tag=$(   echo "$entry" | cut -d'|' -f6)

    if [[ "$(normalize_gpu_name "$first_name")" == *"$(normalize_gpu_name "$tag")"* ]]; then
      matched_tier="$tier"
      matched_fp8="$fp8"
      matched_notes="$notes"

      # Tier-based advisories
      case "$tier" in
        old) issues+=("ADVISORY|This GPU (${first_name}) is older generation. vLLM will work but performance will be lower than modern cards.") ;;
        amd) issues+=("WARNING|AMD GPU detected. vLLM ROCm support on Vast.ai is experimental and may fail. Consider an NVIDIA instance instead.") ;;
      esac
      break
    fi
  done

  if [[ "$matched_tier" == "unknown" ]]; then
    issues+=("ADVISORY|GPU '${first_name}' is not in the known catalogue. It may still work — verify driver compatibility manually.")
  fi

  # ── VRAM mismatch check ────────────────────────────────────────────────────
  local listed_total=$(( OFFER_NUM_GPUS * OFFER_GPU_MEM ))
  if (( total_vram_gb < listed_total - 4 )); then
    issues+=("WARNING|VRAM MISMATCH: Listing claimed ${listed_total}GB but instance only has ${total_vram_gb}GB. The listing was misleading.")
  fi

  # ── GPU count mismatch ─────────────────────────────────────────────────────
  if [[ "$detected_count" != "$TENSOR_PAR" ]]; then
    issues+=("WARNING|GPU COUNT MISMATCH: Expected ${TENSOR_PAR} GPU(s) but found ${detected_count}. Tensor-parallel adjusted automatically.")
    TENSOR_PAR="$detected_count"
  fi

  # ── FP8 advisory ──────────────────────────────────────────────────────────
  if [[ "$matched_fp8" == "no" ]] && [[ "$MODEL_QUANT" == "fp8" ]]; then
    issues+=("ADVISORY|${first_name} has no native FP8 Tensor Cores. FP8 quantization will use software emulation — slower than on RTX 40xx/H100/L40S.")
  fi

  # ── Model VRAM check ──────────────────────────────────────────────────────
  if (( total_vram_gb < MODEL_VRAM_MIN )); then
    issues+=("ERROR|INSUFFICIENT VRAM: Model needs ${MODEL_VRAM_MIN}GB but instance only has ${total_vram_gb}GB. vLLM will likely OOM on startup.")
  fi

  # ── Print catalogue summary ────────────────────────────────────────────────
  echo -e "  ${BOLD}Catalogue match:${NC}\n"
  label "  GPU identified";   echo "${first_name}"
  label "  Tier";
  case "$matched_tier" in
    top) echo -e "${GREEN}${BOLD}Top tier (datacenter)${NC}" ;;
    mid) echo -e "${CYAN}Mid tier (prosumer/workstation)${NC}" ;;
    old) echo -e "${YELLOW}Older generation${NC}" ;;
    amd) echo -e "${MAGENTA}AMD (ROCm)${NC}" ;;
    *)   echo -e "${DIM}Unknown${NC}" ;;
  esac
  label "  FP8 native";
  [[ "$matched_fp8" == "yes" ]] \
    && echo -e "${GREEN}Yes — fast quantized inference${NC}" \
    || echo -e "${YELLOW}No — software FP8 fallback${NC}"
  label "  Detected VRAM";    echo "${total_vram_gb}GB total (${detected_count} GPU(s))"
  label "  Model needs";      echo "${MODEL_VRAM_MIN}GB minimum"
  label "  Notes";            echo "$matched_notes"
  echo ""

  # ── Print issues ──────────────────────────────────────────────────────────
  if [[ ${#issues[@]} -gt 0 ]]; then
    hr
    echo -e "\n  ${BOLD}Issues & Advisories:${NC}\n"
    local has_error=false
    for issue in "${issues[@]}"; do
      local level; level=$(echo "$issue" | cut -d'|' -f1)
      local msg;   msg=$(  echo "$issue" | cut -d'|' -f2)
      case "$level" in
        ERROR)    echo -e "  ${RED}${BOLD}[ERROR]${NC}    $msg"; has_error=true ;;
        WARNING)  echo -e "  ${YELLOW}${BOLD}[WARNING]${NC}  $msg" ;;
        ADVISORY) echo -e "  ${CYAN}${BOLD}[INFO]${NC}     $msg" ;;
      esac
    done
    echo ""

    if [[ "$has_error" == "true" ]]; then
      echo ""
      echo -e "  ${RED}${BOLD}╔══════════════════════════════════════════════════════════╗${NC}"
      echo -e "  ${RED}${BOLD}║  CRITICAL: This instance may not run your model.         ║${NC}"
      echo -e "  ${RED}${BOLD}║  The deployment will continue but vLLM may OOM.          ║${NC}"
      echo -e "  ${RED}${BOLD}╚══════════════════════════════════════════════════════════╝${NC}"
      echo ""
      warn "To destroy this instance immediately and stop billing, run:"
      echo ""
      echo -e "  ${YELLOW}${BOLD}  vastai destroy instance ${NEW_INSTANCE_ID}${NC}"
      echo ""
      warn "Or wait and check logs:"
      echo -e "  ${DIM}\$${NC} ./.deployments/vastai_manage_${NEW_INSTANCE_ID}.sh logs"
      echo ""
      if ! confirm "Continue deployment anyway?"; then
        info "Destroying instance ${NEW_INSTANCE_ID} ..."
        vastai destroy instance "$NEW_INSTANCE_ID"
        success "Destroyed. Billing stopped."
        exit 0
      fi
    fi
  else
    success "All checks passed. GPU is well-suited for this model."
  fi

  hr
  echo ""
}

# ── Save .vastai_connection + deployment manager ──────────────────────────────
save_connection() {
  local vllm_flags="$1"
  local out=".vastai_connection"
  local deploy_dir=".deployments"
  local mgr="./${deploy_dir}/vastai_manage_${NEW_INSTANCE_ID}.sh"
  local tpf="/tmp/vastai_tunnel_${NEW_INSTANCE_ID}.pid"

  mkdir -p "$deploy_dir"

  pgrep -f "ssh.*${LOCAL_PORT}:127.0.0.1:${REMOTE_PORT}" \
    > "$tpf" 2>/dev/null || true

  cat > "$out" <<ENVEOF
# ================================================================
# Vast.ai Deployment  --  $(date -u +"%Y-%m-%dT%H:%M:%SZ")
# source ${out}
# ================================================================
export VASTAI_INSTANCE_ID="${NEW_INSTANCE_ID}"
export VASTAI_API_BASE_URL="http://127.0.0.1:${LOCAL_PORT}"
export VASTAI_MODEL="${MODEL}"
export VASTAI_BACKEND="vllm"
export VASTAI_NUM_GPUS="${TENSOR_PAR}"
export VASTAI_SSH_HOST="${SSH_HOST}"
export VASTAI_SSH_PORT="${SSH_PORT}"
export VASTAI_SSH_KEY="${SSH_KEY_PATH}"
export VASTAI_LOCAL_PORT="${LOCAL_PORT}"
export VASTAI_REMOTE_PORT="${REMOTE_PORT}"
export VASTAI_TUNNEL_PID_FILE="${tpf}"
export VASTAI_MANAGE_SCRIPT="${mgr}"
ENVEOF
  chmod 600 "$out"

  # ── Generate manage script ─────────────────────────────────────────────────
  cat > "$mgr" <<MGEOF
#!/usr/bin/env bash
# ================================================================
# vastai_manage_${NEW_INSTANCE_ID}.sh  --  $(date -u +"%Y-%m-%dT%H:%M:%SZ")
# Instance : ${NEW_INSTANCE_ID}
# Model    : ${MODEL}
# GPUs     : ${TENSOR_PAR}x ${OFFER_GPU_NAME}
# ================================================================
set -euo pipefail

INSTANCE_ID="${NEW_INSTANCE_ID}"
SSH_HOST="${SSH_HOST}"
SSH_PORT="${SSH_PORT}"
SSH_KEY="${SSH_KEY_PATH}"
LOCAL_PORT="${LOCAL_PORT}"
REMOTE_PORT="${REMOTE_PORT}"
MODEL="${MODEL}"
TENSOR_PAR="${TENSOR_PAR}"
GPU_NAME="${OFFER_GPU_NAME}"
VLLM_FLAGS="${vllm_flags}"
SCRIPT_DIR="\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="\$(cd "\${SCRIPT_DIR}/.." && pwd)"
VASTAI_BIN="\${VASTAI_BIN:-vastai}"
if ! command -v "\$VASTAI_BIN" >/dev/null 2>&1 && [[ -x "\$PROJECT_DIR/venv/bin/vastai" ]]; then
  VASTAI_BIN="\$PROJECT_DIR/venv/bin/vastai"
fi

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'
BOLD='\033[1m'; DIM='\033[2m'; NC='\033[0m'
info()    { echo -e "\${CYAN}[INFO]\${NC}  \$*"; }
success() { echo -e "\${GREEN}[OK]\${NC}    \$*"; }
warn()    { echo -e "\${YELLOW}[WARN]\${NC}  \$*"; }
error()   { echo -e "\${RED}[ERROR]\${NC} \$*" >&2; }

_ssh() {
  ssh -i "\$SSH_KEY" -p "\$SSH_PORT" \\
    -o StrictHostKeyChecking=no -o ConnectTimeout=15 \\
    -o ServerAliveInterval=30 "root@\${SSH_HOST}" "\$@"
}

_remote_port_listening() {
  _ssh "python3 -c 'import socket,sys; s=socket.socket(); s.settimeout(2); sys.exit(s.connect_ex((\"127.0.0.1\", \${REMOTE_PORT})))'"
}

_open_tunnel() {
  pkill -f "ssh.*\${LOCAL_PORT}:127.0.0.1:\${REMOTE_PORT}" 2>/dev/null || true
  sleep 1

  local elapsed=0
  while true; do
    if ssh -N -f -i "\$SSH_KEY" -p "\$SSH_PORT" \
      -L "127.0.0.1:\${LOCAL_PORT}:127.0.0.1:\${REMOTE_PORT}" \
      -o StrictHostKeyChecking=no -o ServerAliveInterval=30 \
      -o ServerAliveCountMax=6 -o ExitOnForwardFailure=yes \
      -o ConnectTimeout=20 "root@\${SSH_HOST}" 2>/tmp/vastai_tunnel_\${INSTANCE_ID}.err; then
      success "Tunnel open → http://127.0.0.1:\${LOCAL_PORT}"
      return 0
    fi

    if (( elapsed >= 180 )); then
      error "Tunnel did not open after 180s."
      warn "Last SSH error: \$(tail -n 1 /tmp/vastai_tunnel_\${INSTANCE_ID}.err 2>/dev/null || true)"
      return 1
    fi

    printf "\r  Retrying SSH tunnel ... \${elapsed}s / 180s   "
    sleep 10
    elapsed=\$(( elapsed + 10 ))
  done
}

case "\${1:-help}" in

  # ────────────────────────────────────────────────────────────────
  # GPU / MODEL
  # ────────────────────────────────────────────────────────────────
  gpus)
    info "Live GPU status:"
    _ssh "nvidia-smi --query-gpu=index,name,memory.total,memory.used,utilization.gpu --format=csv"
    ;;

  stop-model)
    _ssh "pkill -f '[v]llm.entrypoints' 2>/dev/null && echo 'vLLM stopped' || echo 'not running'"
    success "Model stopped. VRAM freed."
    warn "Instance is still running — you are still billed at full GPU rate."
    info "To save money, run:  \$0 stop-instance"
    info "To restart model:    \$0 start-model"
    ;;

  start-model)
    info "Starting vLLM (tensor-parallel=\${TENSOR_PAR}) ..."
    _ssh 'PYTHON_BIN=\$(command -v python3 || command -v python); nohup \$PYTHON_BIN -m vllm.entrypoints.openai.api_server '"\${VLLM_FLAGS}"' >> /tmp/vllm.log 2>&1 &'
    success "vLLM starting. Tail logs: \$0 logs"
    ;;

  # ────────────────────────────────────────────────────────────────
  # INSTANCE LIFECYCLE  (this is where billing is controlled)
  # ────────────────────────────────────────────────────────────────

  stop-instance)
    # Stops the instance — GPU is released, disk is kept.
    # Billing drops to a small storage fee (about 0.05-0.15 USD/hr).
    # Use this between sessions. Resume with: start-instance
    info "Stopping instance \$INSTANCE_ID ..."
    info "Closing SSH tunnel first ..."
    pkill -f "ssh.*\${LOCAL_PORT}:127.0.0.1:\${REMOTE_PORT}" 2>/dev/null || true
    "\$VASTAI_BIN" stop instance "\$INSTANCE_ID"
    success "Instance stopped. GPU released."
    success "You are now billed only for disk storage (about 0.05-0.15 USD/hr)."
    info "Resume:  \$0 start-instance"
    ;;

  start-instance)
    # Resumes a stopped instance. GPU is re-allocated.
    # Model does NOT restart automatically — run start-model after.
    info "Starting instance \$INSTANCE_ID ..."
    "\$VASTAI_BIN" start instance "\$INSTANCE_ID"
    info "Waiting for instance to come online ..."
    elapsed=0
    while true; do
      st=""
      st=\$("\$VASTAI_BIN" show instance "\$INSTANCE_ID" --raw 2>/dev/null \\
            | jq -r '.actual_status // .status // "unknown"')
      [[ "\$st" == "running" ]] && { echo ""; success "Instance running."; break; }
      (( elapsed >= 180 )) && { echo ""; warn "Timeout — check: vastai show instance \$INSTANCE_ID"; break; }
      printf "\r  Waiting ... \${elapsed}s  "; sleep 10; elapsed=\$(( elapsed+10 ))
    done
    echo ""
    info "Reopening SSH tunnel ..."
    _open_tunnel
    info "Now restart the model:  \$0 start-model"
    ;;

  # ────────────────────────────────────────────────────────────────
  # TUNNEL
  # ────────────────────────────────────────────────────────────────
  close-tunnel)
    pkill -f "ssh.*\${LOCAL_PORT}:127.0.0.1:\${REMOTE_PORT}" 2>/dev/null && \\
      success "Tunnel closed." || warn "No tunnel found on port \$LOCAL_PORT."
    info "Reopen: \$0 open-tunnel"
    ;;

  open-tunnel)
    _open_tunnel
    if _remote_port_listening; then
      success "vLLM is listening on remote port \${REMOTE_PORT}."
    else
      warn "Tunnel is open, but vLLM is not listening on remote port \${REMOTE_PORT} yet."
      info "Check startup progress:  \$0 logs"
    fi
    ;;

  # ────────────────────────────────────────────────────────────────
  # DIAGNOSTICS
  # ────────────────────────────────────────────────────────────────
  logs)
    info "Tailing /tmp/vllm.log (Ctrl+C to stop) ..."
    _ssh "tail -f /tmp/vllm.log"
    ;;

  test-api)
    curl -sS "http://127.0.0.1:\${LOCAL_PORT}/v1/models"
    ;;

  shell)
    ssh -i "\$SSH_KEY" -p "\$SSH_PORT" -o StrictHostKeyChecking=no "root@\${SSH_HOST}"
    ;;

  status)
    info "Instance \$INSTANCE_ID:"
    "\$VASTAI_BIN" show instance "\$INSTANCE_ID" --raw | \\
      jq '{status:.actual_status, gpu:.gpu_name, num_gpus:.num_gpus,
           cost_per_hr:.dph_total, uptime_mins:.uptime_mins}'
    echo ""
    info "GPUs:"
    _ssh "nvidia-smi --query-gpu=index,name,memory.total,memory.used,utilization.gpu --format=csv" \\
      2>/dev/null || warn "nvidia-smi not reachable — instance may be stopped."
    echo ""
    info "SSH tunnel (port \$LOCAL_PORT):"
    if pgrep -f "ssh.*\${LOCAL_PORT}:127.0.0.1:\${REMOTE_PORT}" >/dev/null 2>&1; then
      success "Tunnel UP → http://127.0.0.1:\${LOCAL_PORT}"
    else
      warn "Tunnel DOWN. Reopen: \$0 open-tunnel"
    fi
    echo ""
    info "Remote vLLM listener (port \$REMOTE_PORT):"
    if _remote_port_listening; then
      success "vLLM LISTENING. Test: \$0 test-api"
    else
      warn "vLLM NOT LISTENING. The tunnel can be up while the API is down."
      info "Check logs: \$0 logs"
    fi
    ;;

  # ────────────────────────────────────────────────────────────────
  # DESTROY (permanent, stops all billing)
  # ────────────────────────────────────────────────────────────────
  destroy)
    echo ""
    echo -e "  \${RED}\${BOLD}╔══════════════════════════════════════════════════════╗\${NC}"
    echo -e "  \${RED}\${BOLD}║  PERMANENT DESTROY — all data lost, billing stops   ║\${NC}"
    echo -e "  \${RED}\${BOLD}╚══════════════════════════════════════════════════════╝\${NC}"
    echo ""
    warn "Instance: \$INSTANCE_ID"
    warn "This cannot be undone. Model will need to be re-downloaded next time."
    echo ""
    read -r -p "  Type instance ID to confirm: " confirm
    [[ "\$confirm" != "\$INSTANCE_ID" ]] && { echo "  Aborted."; exit 0; }
    pkill -f "ssh.*\${LOCAL_PORT}:127.0.0.1:\${REMOTE_PORT}" 2>/dev/null || true
    "\$VASTAI_BIN" destroy instance "\$INSTANCE_ID"
    success "Instance \$INSTANCE_ID destroyed. Billing stopped completely."
    ;;

  # ────────────────────────────────────────────────────────────────
  # HELP
  # ────────────────────────────────────────────────────────────────
  help|*)
    echo ""
    echo -e "  \${CYAN}\${BOLD}vastai_manage_\${INSTANCE_ID}.sh\${NC}  ·  \${TENSOR_PAR}x \${GPU_NAME}  ·  \$MODEL"
    echo ""
    echo -e "  \${BOLD}GPU & Model\${NC}"
    echo "    gpus              Live GPU VRAM + utilization"
    echo "    stop-model        Stop vLLM only (VRAM freed; GPU still billed)"
    echo "    start-model       Start vLLM on existing instance"
    echo ""
    echo -e "  \${BOLD}Instance lifecycle  \${DIM}(controls billing)\${NC}"
    echo "    stop-instance     PAUSE: release GPU, keep disk (~\$0.10/hr)"
    echo "    start-instance    RESUME: re-allocate GPU, reopen tunnel"
    echo ""
    echo -e "  \${BOLD}Tunnel\${NC}"
    echo "    close-tunnel      Close local SSH tunnel"
    echo "    open-tunnel       Reopen SSH tunnel (after sleep/disconnect)"
    echo ""
    echo -e "  \${BOLD}Diagnostics\${NC}"
    echo "    logs              Tail live vLLM logs"
    echo "    test-api          Test local /v1/models endpoint"
    echo "    shell             Interactive SSH shell"
    echo "    status            Full health check"
    echo ""
    echo -e "  \${BOLD}Billing\${NC}"
    echo "    destroy           PERMANENT destroy (zero cost after)"
    echo ""
    echo -e "  \${DIM}Typical session:\${NC}"
    echo "    \$0 start-instance   # resume after pause"
    echo "    \$0 start-model      # start vLLM"
    echo "    ... use agents ..."
    echo "    \$0 stop-instance    # pause to save money"
    echo ""
    echo "  API: http://127.0.0.1:\${LOCAL_PORT}"
    echo ""
    ;;
esac
MGEOF
  chmod +x "$mgr"
  info "Saved: $out  (chmod 600)"
  info "Generated deployment manager: $mgr"
}

# ── Final screen ──────────────────────────────────────────────────────────────
show_complete() {
  clear_screen
  echo ""
  echo -e "${GREEN}${BOLD}"
  echo "  ╔══════════════════════════════════════════════════════════════╗"
  echo "  ║                  Deployment Complete  🚀                     ║"
  echo "  ╚══════════════════════════════════════════════════════════════╝"
  echo -e "${NC}"

  local tv=$(( OFFER_NUM_GPUS * OFFER_GPU_MEM ))
  local mgr="./.deployments/vastai_manage_${NEW_INSTANCE_ID}.sh"
  label "  Instance ID";  echo "$NEW_INSTANCE_ID"
  label "  GPUs";         echo "${TENSOR_PAR}x ${OFFER_GPU_NAME} (${tv}GB)"
  label "  Model";        echo "$MODEL"
  label "  API URL";      echo -e "${BOLD}http://127.0.0.1:${LOCAL_PORT}${NC}"
  label "  Connection";   echo -e "${GREEN}SSH tunnel (encrypted, no public ports)${NC}"
  echo ""; hr

  echo -e "\n  ${BOLD}${CYAN}Use in agents (OpenAI SDK)${NC}"
  echo -e "  ${DIM}from openai import OpenAI${NC}"
  echo -e "  ${DIM}client = OpenAI(base_url=\"http://127.0.0.1:${LOCAL_PORT}/v1\", api_key=\"local\")${NC}"

  echo -e "\n  ${BOLD}${CYAN}Quick test${NC}"
  echo -e "  ${DIM}\$${NC} curl http://127.0.0.1:${LOCAL_PORT}/v1/models"

  echo -e "\n  ${BOLD}${CYAN}Between sessions (saves money)${NC}"
  echo -e "  ${DIM}\$${NC} ${mgr} stop-instance   ${DIM}# pause GPU, keep disk (~\$0.10/hr)${NC}"
  echo -e "  ${DIM}\$${NC} ${mgr} start-instance  ${DIM}# resume (~2-3 min)${NC}"
  echo -e "  ${DIM}\$${NC} ${mgr} start-model     ${DIM}# restart vLLM after resume${NC}"

  echo -e "\n  ${BOLD}${CYAN}During a session${NC}"
  echo -e "  ${DIM}\$${NC} ${mgr} status          ${DIM}# health check${NC}"
  echo -e "  ${DIM}\$${NC} ${mgr} gpus            ${DIM}# live VRAM usage${NC}"
  echo -e "  ${DIM}\$${NC} ${mgr} logs            ${DIM}# live vLLM logs${NC}"
  echo -e "  ${DIM}\$${NC} ${mgr} open-tunnel     ${DIM}# reopen after laptop sleep${NC}"

  echo -e "\n  ${YELLOW}${BOLD}Stop billing completely${NC}"
  echo -e "  ${DIM}\$${NC} ${mgr} destroy"
  echo ""; hr; echo ""
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
  banner
  check_deps
  setup_ssh_key
  select_model
  select_gpu_offer
  configure_options
  confirm_deploy
  deploy
  show_complete
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main
fi
