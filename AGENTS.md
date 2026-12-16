# AGENTS.md

harvester-dev brings up a virtualized Harvester cluster on a local machine for development and testing. Terraform (with the libvirt provider) defines the VMs and networks, Bash scripts handle provisioning and daily operations, and supporting containers serve artifacts (nginx) and an optional S3 backup target (SeaweedFS). All tunables live in `config.yaml` (see [config.yaml.sample](./config.yaml.sample)). See [README.md](./README.md) for the architecture and usage.

## Contribution Policy

- Add an `Assisted-by:`, `Co-authored-by:`, or `Generated-by:` trailer naming yourself to every commit you help write.
- `Signed-off-by` is the human author's certification. Never list an AI tool there.
- Never open a PR or an issue, or post a comment, before the human author has reviewed it.
- A PR does not need a linked issue in this repository.
- Tick the AI disclosure checkbox in the PR template. An AI-generated issue needs a TL;DR under 100 words. The human author must write the TL;DR; never generate it.
