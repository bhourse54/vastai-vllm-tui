#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/vastai_interactive.sh"

source "$SCRIPT"

pass_count=0

pass() {
  printf 'ok - %s\n' "$1"
  pass_count=$((pass_count + 1))
}

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

assert_eq() {
  local expected="$1" actual="$2" name="$3"
  [[ "$actual" == "$expected" ]] || fail "$name: expected '$expected', got '$actual'"
  pass "$name"
}

assert_true() {
  local name="$1"
  shift
  "$@" || fail "$name"
  pass "$name"
}

assert_false() {
  local name="$1"
  shift
  if "$@"; then
    fail "$name"
  fi
  pass "$name"
}

test_gpu_ram_to_gb() {
  assert_eq 24 "$(gpu_ram_to_gb 24576)" "MiB VRAM converts to GB"
  assert_eq 24 "$(gpu_ram_to_gb 24)" "GB VRAM remains GB"
  assert_eq 0 "$(gpu_ram_to_gb '')" "empty VRAM becomes zero"
}

test_gpu_name_matching() {
  assert_eq NVIDIAGEFORCERTX4090 "$(normalize_gpu_name 'NVIDIA GeForce RTX 4090')" "GPU name normalization"
  assert_eq mid "$(gpu_catalogue_field 'NVIDIA GeForce RTX 4090' tier)" "RTX 4090 catalogue match"
  assert_eq top "$(gpu_catalogue_field 'NVIDIA L40S' tier)" "L40S catalogue match"
  assert_eq mid "$(gpu_catalogue_field 'Tesla V100-SXM2-32GB' tier)" "V100 catalogue match"
}

test_quant_compute_compatibility() {
  MODEL_QUANT=awq
  assert_eq 750 "$(model_min_compute_cap)" "AWQ minimum compute capability"
  assert_false "AWQ rejects V100 compute 700" gpu_compatible_with_model 700
  assert_true "AWQ accepts Turing compute 750" gpu_compatible_with_model 750
  assert_true "AWQ accepts Ampere compute 860" gpu_compatible_with_model 860

  MODEL_QUANT=fp8
  assert_eq 890 "$(model_min_compute_cap)" "FP8 minimum compute capability"
  assert_false "FP8 rejects RTX 3090 compute 860" gpu_compatible_with_model 860
  assert_true "FP8 accepts Ada compute 890" gpu_compatible_with_model 890

  MODEL_QUANT=""
  assert_eq 0 "$(model_min_compute_cap)" "unquantized minimum compute capability"
  assert_true "unquantized accepts V100 compute 700" gpu_compatible_with_model 700

  MODEL="nvidia/Gemma-4-26B-A4B-NVFP4"
  MODEL_QUANT=""
  assert_eq 750 "$(model_min_compute_cap)" "NVFP4 model minimum compute capability"
  assert_false "NVFP4 rejects V100 compute 700" gpu_compatible_with_model 700
  assert_true "NVFP4 accepts Turing compute 750" gpu_compatible_with_model 750
}

test_quantization_normalization() {
  assert_eq "" "$(normalize_quantization '')" "empty quantization remains empty"
  assert_eq "" "$(normalize_quantization 'blank')" "blank quantization becomes empty"
  assert_eq "" "$(normalize_quantization ' Blank ')" "blank quantization is trimmed and lowercased"
  assert_eq "" "$(normalize_quantization 'none')" "none quantization becomes empty"
  assert_eq fp8 "$(normalize_quantization ' FP8 ')" "real quantization is trimmed and lowercased"
}

test_gemma_catalogue_flags() {
  local gemma_fp8 gemma_nvfp4 fp8_flags nvfp4_flags fp8_quant nvfp4_quant
  gemma_fp8=$(printf '%s\n' "${MODEL_CATALOGUE[@]}" | grep -F 'google/gemma-4-31B-it')
  gemma_nvfp4=$(printf '%s\n' "${MODEL_CATALOGUE[@]}" | grep -F 'nvidia/Gemma-4-26B-A4B-NVFP4')
  fp8_quant=$(echo "$gemma_fp8" | cut -d'|' -f5)
  nvfp4_quant=$(echo "$gemma_nvfp4" | cut -d'|' -f5)
  fp8_flags=$(echo "$gemma_fp8" | cut -d'|' -f6)
  nvfp4_flags=$(echo "$gemma_nvfp4" | cut -d'|' -f6)

  assert_eq fp8 "$fp8_quant" "Gemma FP8 catalogue quantization is fp8"
  assert_eq "" "$(normalize_quantization "$nvfp4_quant")" "Gemma NVFP4 catalogue has no explicit vLLM quantization flag"
  [[ "$fp8_flags" == *"--max-num-batched-tokens 4096"* ]] || fail "Gemma FP8 flags include batching override"
  pass "Gemma FP8 flags include batching override"
  [[ "$nvfp4_flags" == *"--max-num-batched-tokens 4096"* ]] || fail "Gemma NVFP4 flags include batching override"
  pass "Gemma NVFP4 flags include batching override"
}

test_recommendation_scoring() {
  MODEL="Qwen/Qwen3-32B-AWQ"
  MODEL_QUANT=awq
  MODEL_VRAM_MIN=24
  MODEL_REC_GPUS=1

  local v100_score rtx3090_score a40_score
  v100_score=$(offer_recommendation_score 'Tesla V100' 1 32 0.10 700)
  rtx3090_score=$(offer_recommendation_score 'RTX 3090' 1 24 0.30 860)
  a40_score=$(offer_recommendation_score 'A40' 1 48 0.45 860)

  assert_eq 999999 "$v100_score" "AWQ V100 score is impossible"
  (( rtx3090_score < 999999 )) || fail "RTX 3090 should be valid for AWQ"
  pass "RTX 3090 is valid for AWQ"
  (( a40_score < rtx3090_score )) || fail "A40 should outrank tight 24GB RTX 3090 due to headroom"
  pass "headroom beats cheapest tight fit"

  MODEL_QUANT=fp8
  MODEL_VRAM_MIN=40
  local a100_score l40s_score
  a100_score=$(offer_recommendation_score 'A100 PCIe' 1 80 0.80 800)
  l40s_score=$(offer_recommendation_score 'L40S' 1 48 1.20 890)
  assert_eq 999999 "$a100_score" "FP8 A100 score is impossible"
  (( l40s_score < 999999 )) || fail "L40S should be valid for FP8"
  pass "L40S is valid for FP8"
}

test_context_defaults() {
  MODEL="Qwen/Qwen3-32B-AWQ"
  assert_eq 1536 "$(recommended_context_len 24)" "Qwen3 32B AWQ 24GB tight context default"
  assert_eq 8192 "$(recommended_context_len 32)" "Qwen3 32B AWQ 32GB context default"
  assert_eq 16384 "$(recommended_context_len 48)" "Qwen3 32B AWQ 48GB context default"

  MODEL="Qwen/Qwen2.5-Coder-32B-Instruct-AWQ"
  assert_eq 2048 "$(recommended_context_len 24)" "Qwen2.5 Coder 32B AWQ 24GB context default"
  assert_eq 8192 "$(recommended_context_len 32)" "Qwen2.5 Coder 32B AWQ 32GB context default"

  MODEL="Qwen/Qwen3-32B-FP8"
  assert_eq 8192 "$(recommended_context_len 40)" "Qwen3 32B FP8 40GB context default"
  assert_eq 16384 "$(recommended_context_len 48)" "Qwen3 32B FP8 48GB context default"

  MODEL="Qwen/Qwen3-Coder-30B-A3B-Instruct-FP8"
  assert_eq 8192 "$(recommended_context_len 32)" "Qwen3 Coder 30B 32GB context default"

  MODEL="nvidia/Gemma-4-26B-A4B-NVFP4"
  assert_eq 4096 "$(recommended_context_len 32)" "Gemma 26B NVFP4 32GB context default"
  assert_eq 8192 "$(recommended_context_len 40)" "Gemma 26B NVFP4 40GB context default"

  MODEL="mistralai/Mistral-Small-3.2-24B-Instruct-2506"
  assert_eq 16384 "$(recommended_context_len 48)" "Mistral Small 48GB context default"

  MODEL="Qwen/Qwen2.5-Coder-14B-Instruct-AWQ"
  assert_eq 8192 "$(recommended_context_len 16)" "Qwen2.5 Coder 14B 16GB context default"

  MODEL="mistralai/Mistral-7B-Instruct-v0.3"
  assert_eq 16384 "$(recommended_context_len 24)" "small model 24GB context default"
  assert_eq 32768 "$(recommended_context_len 32)" "small model 32GB context default"
}

test_offer_query_building() {
  MODEL_VRAM_MIN=24
  MODEL_QUANT=awq
  assert_eq "num_gpus=1 gpu_ram>=24 reliability>0.90 inet_up>200 inet_down>200 cuda_max_good>=13.0 compute_cap>=750" \
    "$(build_offer_query 1 '')" \
    "AWQ offer query uses GB VRAM and compute filter"

  MODEL_VRAM_MIN=80
  MODEL_QUANT=""
  assert_eq "num_gpus=2 gpu_ram>=40 reliability>0.90 inet_up>200 inet_down>200 cuda_max_good>=13.0 gpu_name=A100" \
    "$(build_offer_query 2 A100)" \
    "multi-GPU offer query divides VRAM per GPU"

  MODEL_VRAM_MIN=40
  MODEL_QUANT=fp8
  MODEL="Qwen/Qwen3-32B-FP8"
  assert_eq "num_gpus=1 gpu_ram>=40 reliability>0.90 inet_up>200 inet_down>200 cuda_max_good>=13.0 compute_cap>=890" \
    "$(build_offer_query 1 '')" \
    "FP8 offer query requires FP8-generation compute"

  MODEL="nvidia/Gemma-4-26B-A4B-NVFP4"
  MODEL_VRAM_MIN=32
  MODEL_QUANT=""
  assert_eq "num_gpus=1 gpu_ram>=32 reliability>0.90 inet_up>200 inet_down>200 cuda_max_good>=13.0 compute_cap>=750" \
    "$(build_offer_query 1 '')" \
    "NVFP4 offer query requires modelopt-compatible compute"
}

test_gguf_detection() {
  assert_true "GGUF repo name is detected" is_gguf_model_ref "llmfan46/gemma-4-E4B-it-ultra-uncensored-heretic-GGUF"
  assert_true "GGUF filename is detected" is_gguf_model_ref "model-Q4_K_M.gguf"
  assert_true "GGUF URL is detected" is_gguf_model_ref "https://huggingface.co/user/repo/resolve/main/model.Q4_K_M.gguf"
  assert_false "normal vLLM model is not GGUF" is_gguf_model_ref "Qwen/Qwen3-32B-AWQ"
}

test_vllm_guard_rejects_obvious_gguf() {
  MODEL="llmfan46/gemma-4-E4B-it-ultra-uncensored-heretic-GGUF"
  if guard_vllm_model_supported >/tmp/vastai_gguf_guard_test.txt 2>&1; then
    fail "vLLM guard rejects obvious GGUF model"
  fi
  pass "vLLM guard rejects obvious GGUF model"

  MODEL="custom-transformers-model"
  assert_true "vLLM guard accepts normal non-GGUF model ref" guard_vllm_model_supported
}

test_model_summary_optional_fields() {
  MODEL="microsoft/phi-4"
  MODEL_VRAM_MIN=32
  MODEL_REC_GPUS=1
  MODEL_QUANT=""
  MODEL_EXTRA_ARGS=""

  print_model_summary >/tmp/vastai_model_summary_test.txt || fail "model summary should tolerate empty quant and flags"
  grep -Fq "microsoft/phi-4" /tmp/vastai_model_summary_test.txt || fail "model summary includes model name"
  pass "model summary tolerates empty quant and flags"
}

test_ssh_key_registration_detection() {
  local pub_key="ssh-ed25519 AAAATEST vastai-deploy-test"
  local pub_path="/home/anon/.ssh/vastai_deploy_key.pub"
  local keys_by_content keys_by_path keys_empty

  keys_by_content='[{"public_key":"ssh-ed25519 AAAATEST vastai-deploy-test"}]'
  keys_by_path='[{"public_key":"/home/anon/.ssh/vastai_deploy_key.pub"}]'
  keys_empty='[]'

  assert_true "SSH key detection by public key content" ssh_key_already_registered "$keys_by_content" "$pub_key" "$pub_path"
  assert_true "SSH key detection by public key path" ssh_key_already_registered "$keys_by_path" "$pub_key" "$pub_path"
  assert_false "SSH key detection rejects missing key" ssh_key_already_registered "$keys_empty" "$pub_key" "$pub_path"
}

test_model_catalogue_sanity() {
  local entry name model min_vram rec_gpus quant flags
  for entry in "${MODEL_CATALOGUE[@]}"; do
    name=$(echo "$entry" | cut -d'|' -f1)
    model=$(echo "$entry" | cut -d'|' -f2)
    min_vram=$(echo "$entry" | cut -d'|' -f3)
    rec_gpus=$(echo "$entry" | cut -d'|' -f4)
    quant=$(echo "$entry" | cut -d'|' -f5)
    flags=$(echo "$entry" | cut -d'|' -f6)

    [[ -n "$name" ]] || fail "catalogue entry has empty name"
    [[ -n "$model" ]] || fail "catalogue entry '$name' has empty model"
    [[ "$min_vram" =~ ^[0-9]+$ ]] || fail "catalogue entry '$name' has non-numeric VRAM"
    [[ "$rec_gpus" =~ ^[0-9]+$ ]] || fail "catalogue entry '$name' has non-numeric GPU count"
    [[ "$quant" =~ ^(|awq|fp8|gptq)$ ]] || fail "catalogue entry '$name' has unsupported quant '$quant'"
    [[ "$flags" != *"'"* ]] || fail "catalogue entry '$name' flags contain single quote"
    if [[ "$flags" == *"--enable-auto-tool-choice"* && "$flags" != *"--tool-call-parser"* ]]; then
      fail "catalogue entry '$name' enables auto tool choice without a tool parser"
    fi
  done
  pass "model catalogue entries are well-formed"
}

test_expected_model_ids_present() {
  local models
  models=$(printf '%s\n' "${MODEL_CATALOGUE[@]}" | cut -d'|' -f2)

  local expected=(
    Qwen/Qwen3-32B-FP8
    Qwen/Qwen3-32B-AWQ
    Qwen/Qwen3-Coder-Next
    Qwen/Qwen3-Coder-30B-A3B-Instruct-FP8
    Qwen/Qwen3-Coder-30B-A3B-Instruct
    Qwen/Qwen3-30B-A3B
    Qwen/Qwen2.5-Coder-32B-Instruct-AWQ
    Qwen/Qwen2.5-Coder-14B-Instruct-AWQ
    Qwen/Qwen2.5-Coder-7B-Instruct-AWQ
    Qwen/Qwen2.5-7B-Instruct
    deepseek-ai/DeepSeek-Coder-V2-Lite-Instruct
    microsoft/phi-4
    google/gemma-4-E2B-it
    google/gemma-4-E4B-it
    mistralai/Mistral-Small-3.2-24B-Instruct-2506
    meta-llama/Llama-3.1-8B-Instruct
    NousResearch/Hermes-3-Llama-3.1-8B
  )

  local id
  for id in "${expected[@]}"; do
    echo "$models" | grep -Fxq "$id" || fail "expected model missing: $id"
  done
  pass "expected model IDs are present"
}

test_create_uses_cancel_unavail() {
  grep -Fq -- '--cancel-unavail' "$SCRIPT" || fail "create instance should use --cancel-unavail"
  pass "create instance uses --cancel-unavail"
}

test_start_model_defers_python_lookup_to_remote() {
  grep -Fq '_ssh '\''PYTHON_BIN=\$(command -v python3 || command -v python); nohup \$PYTHON_BIN' "$SCRIPT" \
    || fail "generated start-model should defer python lookup to remote shell"
  pass "generated start-model defers python lookup to remote shell"
}

test_offer_query_filters_vllm_cuda_requirement() {
  grep -Fq 'cuda_max_good>=${VLLM_MIN_CUDA}' "$SCRIPT" \
    || fail "offer query should filter by vLLM image CUDA requirement"
  pass "offer query filters by vLLM image CUDA requirement"
}

test_deploy_opens_tunnel_and_saves_manager_before_api_wait() {
  local tunnel_line api_wait_line manager_open_line save_lines first_save_line
  tunnel_line=$(grep -n 'while ! open_ssh_tunnel_with_retry; do' "$SCRIPT")
  api_wait_line=$(grep -n 'until curl -sf --max-time 5 "http://127.0.0.1:${LOCAL_PORT}/v1/models"' "$SCRIPT")
  manager_open_line=$(grep -n 'open-tunnel)' "$SCRIPT")
  save_lines=$(grep -n 'save_connection "$vllm_flags"' "$SCRIPT")
  tunnel_line=${tunnel_line%%:*}
  api_wait_line=${api_wait_line%%:*}
  manager_open_line=${manager_open_line%%:*}
  first_save_line=${save_lines%%$'\n'*}
  first_save_line=${first_save_line%%:*}

  [[ -n "$tunnel_line" && -n "$api_wait_line" ]] || fail "deploy tunnel/API wait lines should exist"
  (( tunnel_line < api_wait_line )) || fail "deploy should open tunnel before API readiness wait"
  pass "deploy opens tunnel before API readiness wait"

  [[ -n "$first_save_line" ]] || fail "deploy should save manager before API readiness wait"
  (( first_save_line < api_wait_line )) || fail "deploy should save manager before API readiness wait"
  pass "deploy saves manager before API readiness wait"

  (( first_save_line < tunnel_line )) || fail "deploy should save manager before opening the tunnel"
  pass "deploy saves manager before tunnel open"

  [[ -n "$manager_open_line" ]] || fail "generated manager should include open-tunnel command"
  grep -Fq '_open_tunnel()' "$SCRIPT" \
    || fail "generated manager should include tunnel retry helper"
  grep -Fq 'ssh -N -f -i "\$SSH_KEY" -p "\$SSH_PORT"' "$SCRIPT" \
    || fail "generated manager open-tunnel should background SSH tunnel"
  pass "generated manager includes background open-tunnel command"
}

test_tunnel_failures_are_retriable_and_safe() {
  grep -Fq 'TUNNEL_OPEN_WAIT_SECONDS=180' "$SCRIPT" \
    || fail "tunnel retry wait constant should exist"
  grep -Fq 'open_ssh_tunnel_with_retry' "$SCRIPT" \
    || fail "deploy should retry SSH tunnel opening"
  grep -Fq 'handle_tunnel_open_failure' "$SCRIPT" \
    || fail "deploy should handle repeated tunnel failures safely"
  grep -Fq 'The deployment manager has already been saved' "$SCRIPT" \
    || fail "tunnel failure handler should mention saved billing controls"
  grep -Fq 'Retry tunnel for another 3 minutes' "$SCRIPT" \
    || fail "tunnel failure handler should offer retry"
  pass "tunnel failures are retriable and safe"
}

test_wait_messages_are_uniform() {
  grep -Fq 'INSTANCE_START_WAIT_SECONDS=1200' "$SCRIPT" \
    || fail "instance wait constant should be 1200 seconds"
  grep -Fq 'MODEL_READY_WAIT_SECONDS=600' "$SCRIPT" \
    || fail "model wait constant should be 600 seconds"
  grep -Fq 'Keep waiting another 20 minutes?' "$SCRIPT" \
    || fail "instance timeout prompt should match 1200 second wait window"
  grep -Fq 'Status: ${YELLOW}${st}${NC} ... ${elapsed}s / ${INSTANCE_START_WAIT_SECONDS}s' "$SCRIPT" \
    || fail "instance wait counter should use wait constant"
  grep -Fq 'Waiting for vLLM ... ${mel}s / ${MODEL_READY_WAIT_SECONDS}s' "$SCRIPT" \
    || fail "model wait counter should show wait constant"
  grep -Fq 'Keep waiting another 10 minutes?' "$SCRIPT" \
    || fail "model timeout prompt should match 600 second wait window"
  pass "wait messages use uniform constants"
}

test_deploy_does_not_complete_when_api_unready() {
  grep -Fq 'handle_vllm_readiness_timeout' "$SCRIPT" \
    || fail "deploy should handle vLLM readiness timeout"
  grep -Fq 'Deployment is not complete until the local API responds' "$SCRIPT" \
    || fail "unready API timeout should not be marked complete"
  grep -Fq 'Deployment is not marked complete because the API did not respond' "$SCRIPT" \
    || fail "manual-debug path should avoid completion wording"
  pass "deploy does not complete when API is unready"
}

test_generated_manager_uses_python_port_probe() {
  grep -Fq '_remote_port_listening()' "$SCRIPT" \
    || fail "generated manager should include remote port probe helper"
  grep -Fq 's.connect_ex((\"127.0.0.1\", \${REMOTE_PORT}))' "$SCRIPT" \
    || fail "remote port probe should use Python socket connect"
  grep -Fq 'if _remote_port_listening; then' "$SCRIPT" \
    || fail "status/open-tunnel should use remote port probe helper"
  pass "generated manager uses Python remote port probe"
}

test_custom_local_port_propagates_to_generated_files() {
  local tmpdir
  tmpdir=$(mktemp -d)
  (
    cd "$tmpdir"
    NEW_INSTANCE_ID=123456
    MODEL="test/model"
    TENSOR_PAR=1
    OFFER_GPU_NAME="Test GPU"
    SSH_HOST="ssh.example.test"
    SSH_PORT=2222
    SSH_KEY_PATH="/tmp/test_key"
    LOCAL_PORT=11999
    REMOTE_PORT=8000

    save_connection "--model test/model --host 127.0.0.1 --port 8000"

    grep -Fq 'export VASTAI_API_BASE_URL="http://127.0.0.1:11999"' .vastai_connection \
      || fail "custom local port should be written to API base URL"
    grep -Fq 'export VASTAI_LOCAL_PORT="11999"' .vastai_connection \
      || fail "custom local port should be written to connection metadata"
    local mgr=".deployments/vastai_manage_123456.sh"
    [[ -f "$mgr" ]] || fail "deployment-specific manager should be generated"
    grep -Fq 'export VASTAI_MANAGE_SCRIPT="./.deployments/vastai_manage_123456.sh"' .vastai_connection \
      || fail "connection metadata should include deployment manager path"
    grep -Fq 'LOCAL_PORT="11999"' "$mgr" \
      || fail "custom local port should be written to generated manager"
    grep -Fq 'http://127.0.0.1:${LOCAL_PORT}/v1/models' "$mgr" \
      || fail "generated manager test-api should use LOCAL_PORT variable"
    grep -Fq '127.0.0.1:${LOCAL_PORT}:127.0.0.1:${REMOTE_PORT}' "$mgr" \
      || fail "generated manager tunnel should use LOCAL_PORT variable"
  )
  rm -rf "$tmpdir"
  pass "custom local port propagates to generated files"
}

assert_log_failure_code() {
  local expected_code="$1" log_text="$2" name="$3"
  local classification code
  classification=$(classify_vllm_log_failure "$log_text") || fail "$name: expected fatal classification"
  code=$(echo "$classification" | cut -d'|' -f1)
  assert_eq "$expected_code" "$code" "$name"
}

test_vllm_log_failure_classification() {
  assert_log_failure_code cuda_driver \
    "RuntimeError: cudaGetDeviceCount() Error 803: system has unsupported display driver / cuda driver combination" \
    "CUDA driver mismatch is classified"
  assert_log_failure_code bad_quantization \
    "non-default args: {'quantization': 'blank'} --quantization blank" \
    "blank quantization is classified"
  assert_log_failure_code quant_gpu \
    "The quantization method awq is not supported. Minimum capability: 75. Current capability: 70." \
    "unsupported quantization GPU is classified"
  assert_log_failure_code gemma_batching \
    "max_tokens_per_mm_item (2496) is larger than max_num_batched_tokens (2048)" \
    "Gemma batching failure is classified"
  assert_log_failure_code context_too_large \
    "max seq len is larger than the maximum number of tokens that can be stored in KV cache" \
    "KV cache context failure is classified"
  assert_log_failure_code oom \
    "torch.OutOfMemoryError: CUDA out of memory" \
    "CUDA OOM is classified"
  assert_log_failure_code hf_access \
    "huggingface_hub.errors.GatedRepoError: 403 Client Error. Unauthorized" \
    "Hugging Face access failure is classified"
  assert_false "healthy startup log is not fatal" classify_vllm_log_failure "INFO downloading weights; INFO compiling kernels"
}

test_current_manager_syntax_if_present() {
  local managers=("$ROOT_DIR"/.deployments/vastai_manage_*.sh)
  if [[ -e "${managers[0]}" ]]; then
    local mgr
    for mgr in "${managers[@]}"; do
      bash -n "$mgr" || fail "deployment manager syntax: $mgr"
    done
    pass "deployment manager syntax"
  else
    pass "deployment manager absent"
  fi
}

bash -n "$SCRIPT" || fail "main script syntax"
pass "main script syntax"

test_gpu_ram_to_gb
test_gpu_name_matching
test_quant_compute_compatibility
test_quantization_normalization
test_gemma_catalogue_flags
test_recommendation_scoring
test_context_defaults
test_offer_query_building
test_gguf_detection
test_vllm_guard_rejects_obvious_gguf
test_model_summary_optional_fields
test_ssh_key_registration_detection
test_model_catalogue_sanity
test_expected_model_ids_present
test_create_uses_cancel_unavail
test_start_model_defers_python_lookup_to_remote
test_offer_query_filters_vllm_cuda_requirement
test_deploy_opens_tunnel_and_saves_manager_before_api_wait
test_tunnel_failures_are_retriable_and_safe
test_wait_messages_are_uniform
test_deploy_does_not_complete_when_api_unready
test_generated_manager_uses_python_port_probe
test_custom_local_port_propagates_to_generated_files
test_vllm_log_failure_classification
test_current_manager_syntax_if_present

printf '\n%d tests passed\n' "$pass_count"
