# Security Policy

## Supported Versions

Only the current main branch is supported before the first tagged release.

## Reporting A Vulnerability

Please do not publish active credentials, instance IDs tied to live systems, SSH keys, API keys, or Hugging Face tokens in public issues.

If you find a security problem, open a private advisory or contact the maintainer privately if the repository enables that workflow.

## Credential Handling

This project should never require committing credentials.

Keep these local and untracked:

- Vast.ai API keys
- Hugging Face tokens
- SSH private keys
- `.vastai_connection`
- `.deployments/`
- `.vault/`

The generated API endpoint is intended to be private through SSH tunneling only. Do not expose the vLLM port publicly unless you understand and accept the risk.
