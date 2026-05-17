# Contributing

## Development Setup

Install the runtime dependencies listed in `README.md`, then run:

```bash
bash -n vastai_interactive.sh
./tests/test_vastai_interactive.sh
```

## Guidelines

- Keep the first public release vLLM-only.
- Do not add llama.cpp/GGUF support without adding explicit backend selection and tests.
- Prefer small, focused changes.
- Add or update regression tests for every bug fix.
- Do not commit generated deployment managers or connection metadata.
- Do not commit secrets, tokens, or SSH keys.

## Compatibility Changes

When adding a model profile, include:

- Minimum VRAM.
- Recommended GPU count.
- Quantization value, if any.
- Required vLLM flags.
- Tests for any special flags or GPU capability rules.
