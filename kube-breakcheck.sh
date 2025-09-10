#!/usr/bin/env bash
set -euo pipefail

# Requires: kubectl, jq
#
# Usage:
#   ./kube-breakcheck.sh                # will prompt for target version
#   TARGET_VERSION=1.29 ./kube-breakcheck.sh   

# ---- helpers ---------------------------------------------------------------

err() { echo >&2 "ERROR: $*"; }
info() { echo "==> $*"; }
note() { echo "  - $*"; }

require_bin() {
  command -v "$1" >/dev/null 2>&1 || { err "Missing dependency: $1"; exit 1; }
}

normalize_ver() {
  # Accept "1.29" or "v1.29" -> "1.29"
  local v="${1#v}"
  echo "$v"
}

ver_le() {
  # return 0 if $1 <= $2 (both like "1.28")
  local a b
  a=$(printf '%s\n' "$1" | awk -F. '{printf "%d%03d\n",$1,$2}')
  b=$(printf '%s\n' "$2" | awk -F. '{printf "%d%03d\n",$1,$2}')
  [[ "$a" -le "$b" ]]
}

extract_removal_version() {
  # Input: deprecationWarning string
  # Tries to extract "1.xx" from phrases like "will be removed in v1.29".
  # Prints nothing if not found.
  local s="$1"
  # Look for v1.xx or 1.xx
  if [[ "$s" =~ [vV]?1\.([0-9]{1,2}) ]]; then
    echo "1.${BASH_REMATCH[1]}"
  fi
}

list_groups_versions() {
  # Output lines "GROUP VERSION PATH_KIND"
  # PATH_KIND is "core" for /api, "named" for /apis/<group>
  kubectl get --raw /api 2>/dev/null | jq -r '.versions[]? | @sh "core \(. )"' | sed "s/'//g" | awk '{print $1, $2, "core"}'
  kubectl get --raw /apis 2>/dev/null | jq -r '.groups[]? | .name as $g | .versions[]? | @sh "\($g) \(.version)"' \
    | sed "s/'//g" | awk '{print $1, $2, "named"}'
}

get_resources_json() {
  local group="$1" ver="$2" kind="$3"
  if [[ "$kind" == "core" ]]; then
    kubectl get --raw "/api/${ver}" 2>/dev/null
  else
    kubectl get --raw "/apis/${group}/${ver}" 2>/dev/null
  fi
}

# ---- main ------------------------------------------------------------------

require_bin kubectl
require_bin jq

CTX="$(kubectl config current-context 2>/dev/null || true)"
if [[ -z "$CTX" ]]; then
  err "No active kubectl context. Use kubectx to select one, then retry."
  exit 1
fi

if [[ -z "${TARGET_VERSION:-}" ]]; then
  read -rp "Target Kubernetes minor version (e.g., 1.29): " TARGET_VERSION
fi
TARGET_VERSION="$(normalize_ver "$TARGET_VERSION")"
if ! [[ "$TARGET_VERSION" =~ ^1\.[0-9]{1,2}$ ]]; then
  err "Invalid target version: '$TARGET_VERSION' (expected e.g. 1.29)"
  exit 1
fi

info "Active context: $CTX"
CLUSTER_VER_JSON="$(kubectl version -o json 2>/dev/null || true)"
SERVER_MINOR="$(echo "$CLUSTER_VER_JSON" | jq -r '.serverVersion.minor // empty' | sed 's/[^0-9].*//')"
SERVER_MAJOR="$(echo "$CLUSTER_VER_JSON" | jq -r '.serverVersion.major // empty')"
if [[ -n "$SERVER_MAJOR" && -n "$SERVER_MINOR" ]]; then
  info "Server version: ${SERVER_MAJOR}.${SERVER_MINOR}"
else
  note "Could not retrieve server version (RBAC?). Continuing anyway."
fi

info "Checking for APIs that will be REMOVED by v${TARGET_VERSION} ..."

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FOUND=0

# 1) Built-in APIs via discovery
while read -r GROUP VER KIND; do
  RES_JSON="$(get_resources_json "$GROUP" "$VER" "$KIND" || true)"
  [[ -z "$RES_JSON" ]] && continue

  # Each resource: name, singularName, namespaced, kind, verbs[], shortNames[], deprecated?, deprecationWarning?
  echo "$RES_JSON" | jq -c '.resources[]? | {group:"'"$GROUP"'", version:"'"$VER"'", name:.name, namespaced:.namespaced, deprecated:(.deprecated//false), deprecationWarning:(.deprecationWarning//"")}' \
    > "$TMP/res.${GROUP}.${VER}.json" || true

  while read -r line; do
    dep=$(jq -r '.deprecated' <<<"$line")
    [[ "$dep" != "true" ]] && continue

    warn=$(jq -r '.deprecationWarning' <<<"$line")
    removal="$(extract_removal_version "$warn" || true)"

    if [[ -n "$removal" ]] && ver_le "$removal" "$TARGET_VERSION"; then
      group=$(jq -r '.group' <<<"$line")
      version=$(jq -r '.version' <<<"$line")
      rname=$(jq -r '.name' <<<"$line")
      ns=$(jq -r '.namespaced' <<<"$line")

      ((FOUND++))
      echo
      echo "🚨 Will be REMOVED by v${TARGET_VERSION}: ${rname}  (group=${group:-core}, version=${version})"
      note "deprecationWarning: $warn"

      # List existing objects (if any)
      if [[ "$ns" == "true" ]]; then
        # namespaced
        if kubectl api-resources | awk '{print $1}' | grep -qx "$rname"; then
          note "Existing objects:"
          if ! kubectl get "$rname" --all-namespaces -o name 2>/dev/null | sed 's/^/    • /'; then
            note "  (Could not list objects; RBAC or discovery mismatch.)"
          fi
        else
          note "Resource alias not directly listable via short name; try full GVR."
        fi
      else
        # cluster-scoped
        if kubectl api-resources --namespaced=false | awk '{print $1}' | grep -qx "$rname"; then
          note "Existing objects:"
          if ! kubectl get "$rname" -o name 2>/dev/null | sed 's/^/    • /'; then
            note "  (Could not list objects; RBAC or discovery mismatch.)"
          fi
        else
          note "Resource alias not directly listable via short name; try full GVR."
        fi
      fi
    fi
  done < "$TMP/res.${GROUP}.${VER}.json"

done < <(list_groups_versions)

# 2) CRDs: flag deprecated CRD versions that announce removals by/at your target
CRDS_JSON="$(kubectl get crds.apiextensions.k8s.io -o json 2>/dev/null || true)"
if [[ -n "$CRDS_JSON" && "$CRDS_JSON" != "null" ]]; then
  echo "$CRDS_JSON" \
    | jq -c '.items[] | {name:.metadata.name, versions:.spec.versions[]? | {name, served, storage, deprecated:(.deprecated//false), deprecationWarning:(.deprecationWarning//"")}}' \
    | while read -r line; do
        crd=$(jq -r '.name' <<<"$line")
        vname=$(jq -r '.versions.name' <<<"$line")
        dep=$(jq -r '.versions.deprecated' <<<"$line")
        [[ "$dep" != "true" ]] && continue
        warn=$(jq -r '.versions.deprecationWarning' <<<"$line")
        removal="$(extract_removal_version "$warn" || true)"
        if [[ -n "$removal" ]] && ver_le "$removal" "$TARGET_VERSION"; then
          ((FOUND++))
          echo
          echo "🚨 CRD version REMOVAL by v${TARGET_VERSION}: ${crd} (version=${vname})"
          note "deprecationWarning: $warn"
          # Try to list objects if the CRD is still served
          if kubectl get "$crd" >/dev/null 2>&1; then
            note "Existing objects (first 20):"
            kubectl get "$crd" -A --no-headers 2>/dev/null | head -n 20 | sed 's/^/    • /'
          fi
        fi
      done
fi

echo
if [[ "$FOUND" -eq 0 ]]; then
  echo "✅ No API removals detected by v${TARGET_VERSION} based on current deprecation warnings in this cluster."
  echo "   (This checks discovery + CRDs. Admission/feature-gate changes are out of scope.)"
else
  echo "⚠️  Found $FOUND breaking removal(s) by v${TARGET_VERSION}. See details above."
fi
