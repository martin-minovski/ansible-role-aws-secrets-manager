#!/usr/bin/env bash
# Run an Ansible playbook with secrets fetched from AWS Secrets Manager.
# Secrets are scoped to vaults declared via the role's required_vaults
# variable and written to a mode-600 temp file consumed by ansible via -e @file
# (never on argv/env).
#
# Usage:
#   ./scripts/ansible-playbook.sh <playbook.yml> [extra-ansible-flags...]
#
# AWS profile (optional):
#   export AWS_PROFILE=my-profile
#
# Declare required vaults via the role's required_vaults variable.
# For example:
#   roles:
#     - role: aws_secrets_manager_vaults
#       vars:
#         required_vaults:
#           vault_one: [key_one]
#           vault_two: [key_one, key_two]
#         expand_vaults:
#           - vault_one   # sets key_one
#           - vault_two   # overwrites key_one; also adds key_two
#
# Reference secrets in later plays as aws_vaults["<vault>"]["<key>"]
# or promoted into the Ansible var space via expand_vaults.
# Mark secret-consuming tasks with no_log: true.

set -euo pipefail

# --- usage ---
if [[ $# -lt 1 ]]; then
    cat <<'USAGE' >&2
Usage: scripts/ansible-playbook.sh <playbook.yml> [extra-ansible-flags...]

Declare required vaults via required_vaults on any play:
   roles:
     - role: aws_secrets_manager_vaults
       vars:
         required_vaults:
           vault_one: [key_one]
           vault_two: [key_one, key_two]
         expand_vaults:
           - vault_one   # sets key_one
           - vault_two   # overwrites key_one; also adds key_two

Reference secrets as: aws_vaults["<vault>"]["<key>"]
USAGE
    exit 64
fi

PLAYBOOK="$1"; shift

[[ -f "$PLAYBOOK" ]] || { echo "ERROR: playbook not found: $PLAYBOOK" >&2; exit 1; }

# Resolve playbook to an absolute path; keep the caller's working directory.
PLAYBOOK="$(cd "$(dirname "$PLAYBOOK")" && pwd)/$(basename "$PLAYBOOK")"

for _cmd in ansible-playbook aws jq; do
    command -v "$_cmd" >/dev/null 2>&1 || { echo "ERROR: '$_cmd' not on PATH" >&2; exit 1; }
done

_aws_profile_args=()
if [[ -n "${AWS_PROFILE:-}" ]]; then
    _aws_profile_args=(--profile "$AWS_PROFILE")
fi

# --- AWS auth: attempt SSO login if not already authenticated ---
if ! aws sts get-caller-identity "${_aws_profile_args[@]}" &>/dev/null; then
    if [[ -n "${AWS_PROFILE:-}" ]]; then
        echo "Not authenticated; running 'aws sso login --profile=${AWS_PROFILE}'..." >&2
    else
        echo "Not authenticated; running 'aws sso login'..." >&2
    fi
    _sso_err=$(mktemp)
    if ! aws sso login "${_aws_profile_args[@]}" 2>"$_sso_err"; then
        _err_text=$(cat "$_sso_err"); rm -f "$_sso_err"
        if [[ "$_err_text" == *"configure sso"* || "$_err_text" == *"sso-session"* \
              || "$_err_text" == *"not configured"* || "$_err_text" == *"could not be found"* ]]; then
            echo "ERROR: AWS SSO not configured. Run 'aws configure sso' first." >&2
        else
            echo "ERROR: 'aws sso login' failed:" >&2
            echo "$_err_text" >&2
        fi
        exit 1
    fi
    rm -f "$_sso_err"
    aws sts get-caller-identity "${_aws_profile_args[@]}" &>/dev/null \
        || { echo "ERROR: still not authenticated after SSO login." >&2; exit 1; }
fi

# --- parse vault names from required_vaults top-level keys ---
# Handles any YAML indentation depth; deduplicated, order-preserving across plays.
_vault_names=()
while IFS= read -r _v; do
    _vault_names+=("$_v")
done < <(
    awk '
        /required_vaults:[[:space:]]*(#.*)?$/ {
            in_vgk    = 1
            vault_ind = -1
            match($0, /^[[:space:]]*/)
            vgk_ind = RLENGTH
            next
        }
        in_vgk {
            if ($0 ~ /^[[:space:]]*$/ || $0 ~ /^[[:space:]]*#/) next
            match($0, /^[[:space:]]*/)
            cur_ind = RLENGTH
            # back to required_vaults level or above → end of block
            if (cur_ind <= vgk_ind) { in_vgk = 0; next }
            # first non-list line deeper than required_vaults sets vault key indent
            if (vault_ind == -1 && $0 !~ /^[[:space:]]*-/) vault_ind = cur_ind
            # collect identifiers at that indent level
            if (cur_ind == vault_ind && $0 !~ /^[[:space:]]*-/) {
                key = $0
                sub(/^[[:space:]]*/, "", key)
                sub(/:.*$/,          "", key)
                gsub(/[[:space:]]/, "", key)
                if (key != "" && !seen[key]++) print key
            }
        }
    ' "$PLAYBOOK"
)

if [[ ${#_vault_names[@]} -eq 0 ]]; then
    echo "WARN: $PLAYBOOK declares no required_vaults; running without aws_vaults." >&2
    echo "WARN: playbooks using aws_secrets_manager_vaults will fail unless aws_vaults is supplied elsewhere." >&2
    exec ansible-playbook "$PLAYBOOK" "$@"
fi

echo "Fetching ${#_vault_names[@]} vault(s): ${_vault_names[*]}" >&2

# --- temp file for secrets (deleted on any exit) ---
EXTRA_VARS_FILE="$(mktemp)"
chmod 600 "$EXTRA_VARS_FILE"
trap 'rm -f -- "$EXTRA_VARS_FILE"' EXIT INT TERM HUP

set +x  # keep secrets out of xtrace

# --- fetch each vault from AWS Secrets Manager ---
_aws_vaults_json="{}"
for _vault in "${_vault_names[@]}"; do
    echo "  Fetching: $_vault" >&2
    _secret_val=$(aws secretsmanager get-secret-value \
        --secret-id "$_vault" --query SecretString --output text \
        "${_aws_profile_args[@]}" 2>&1) || {
        echo "ERROR: failed to fetch vault '$_vault' (secret-id: '$_vault'):" >&2
        echo "$_secret_val" >&2
        exit 1
    }
    [[ -z "$_secret_val" || "$_secret_val" == "None" ]] \
        && { echo "ERROR: vault '$_vault' returned an empty SecretString." >&2; exit 1; }
    _aws_vaults_json=$(jq -n \
        --argjson cur "$_aws_vaults_json" \
        --arg key "$_vault" \
        --argjson val "$_secret_val" \
        '$cur + {($key): $val}')
done

printf '{"aws_vaults":%s}' "$_aws_vaults_json" > "$EXTRA_VARS_FILE"

# --- run ansible ---
echo "Running $PLAYBOOK..." >&2
ansible-playbook "$PLAYBOOK" -e "@$EXTRA_VARS_FILE" "$@"
