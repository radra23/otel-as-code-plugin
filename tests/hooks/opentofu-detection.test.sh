#!/usr/bin/env bash
# tests/hooks/opentofu-detection.test.sh
# Locks #166: terraform-gen and /otel-backend must resolve terraform vs tofu rather than
# hard-coding `terraform` — a tofu-only host has no `terraform` binary at all.
set -uo pipefail
cd "$(dirname "$0")/../.."
source tests/hooks/lib/prose.sh   # prose / flat: phrases match across line breaks (#259)
pass=0; fail=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass+1)); else echo "FAIL: $1"; fail=$((fail+1)); fi; }

GEN="agents/terraform-gen.md"
CMD="commands/otel-backend.md"
SKILL="skills/terraform-patterns/SKILL.md"

check "generator defines the Detect Terraform vs OpenTofu section" \
  'prose "$GEN" | grep -qF "## Detect Terraform vs OpenTofu, before anything else"'
check "generator checks lock-file evidence (registry.opentofu.org) before PATH" \
  'grep -qF "registry.opentofu.org" "$GEN" && prose "$GEN" | grep -qF "Lock-file evidence wins when present"'
check "generator falls back to checking PATH for terraform and tofu" \
  'prose "$GEN" | grep -qF "command -v terraform" && prose "$GEN" | grep -qF "command -v tofu"'
check "generator uses <TF_BIN> in the generation steps, not a hard-coded terraform" \
  'prose "$GEN" | grep -qF "<TF_BIN> -chdir=<output_dir> fmt" \
   && prose "$GEN" | grep -qF "<TF_BIN> -chdir=<output_dir> init" \
   && prose "$GEN" | grep -qF "<TF_BIN> -chdir=<output_dir> validate"'
check "generator uses <TF_BIN> in the main.tf header's Next steps comment" \
  'grep -qF "#   <TF_BIN> init" "$GEN" && grep -qF "#   <TF_BIN> plan" "$GEN" && grep -qF "#   <TF_BIN> apply" "$GEN"'
check "generator uses <TF_BIN> in its returned summary block" \
  'prose "$GEN" | grep -qF "<TF_BIN> fmt:" && prose "$GEN" | grep -qF "<TF_BIN> validate:"'
check "generator's optional schema-verify step also uses the resolved <TF_BIN>, not a literal terraform binary" \
  'prose "$GEN" | grep -qF "The resolved \`<TF_BIN>\` binary"'

# Teeth check: a hard-coded `terraform -chdir=` (the exact pre-#166 bug) must not reappear.
check "teeth: no hard-coded 'terraform -chdir=' remains in the generation steps" \
  '! prose "$GEN" | grep -qF "terraform -chdir=<output_dir>"'
check "teeth: no hard-coded literal 'terraform init'/'terraform plan'/'terraform apply' next-steps remain" \
  '! grep -qE "^\s*(#\s*)?terraform (init|plan|apply)\s*$" "$GEN"'

check "otel-backend defers to the subagent-resolved binary name, not a hard-coded terraform" \
  'prose "$CMD" | grep -qF "<TF_BIN> init" && prose "$CMD" | grep -qF "<TF_BIN> plan" && prose "$CMD" | grep -qF "<TF_BIN> apply" \
   && ! prose "$CMD" | grep -qF "terraform init && terraform plan && terraform apply"'
check "otel-backend explains it mirrors whichever binary the subagent printed" \
  'prose "$CMD" | grep -qi "SAME binary name"'

check "terraform-patterns skill documents the tofu fallback, not a bare terraform fmt/validate instruction" \
  'prose "$SKILL" | grep -qF "tofu fmt" && prose "$SKILL" | grep -qF "tofu validate" && grep -qF "#166" "$SKILL"'

echo ""
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
