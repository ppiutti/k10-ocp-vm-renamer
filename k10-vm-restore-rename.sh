#!/usr/bin/env bash
# =============================================================================
# k10-vm-restore-rename.sh
# -----------------------------------------------------------------------------
# Restore a KubeVirt / OpenShift Virtualization VM under a NEW name using Veeam
# Kasten (8.5.x+), into the same OR a different namespace, with an optional
# post-restore disk rename (clone & swap).
#
# Namespace decision tree (keyed on destination vs source namespace):
#   * Different namespace .......... always allowed (source VM state irrelevant).
#   * Same namespace, source ABSENT  allowed  (source VM object AND its disks are
#       gone) -> confirm and restore.
#   * Same namespace, source PRESENT the source VM and/or its disks still occupy
#       the namespace -> cannot coexist (PVC/DataVolume name collision). You are
#       offered: ABORT (back to menu) or REPLACE (guarded permanent deletion of
#       the source VM + disks, then restore).
#
# Disks keep their ORIGINAL names by default (renaming exported volumes breaks
# the repository lookup). The optional clone-and-swap step gives them new names.
#
# Requirements: bash 3.2+ (macOS ok), kubectl. python3 + CDI only for the
# optional disk-rename step. Keep this script, the template, and the disk helper
# in the same directory.
# =============================================================================
set -euo pipefail

# ---- config (env overridable) -----------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd || echo .)"
TEMPLATE_FILE="${TEMPLATE_FILE:-$SCRIPT_DIR/vm-rename-transformset.template.yaml}"
DISK_HELPER="${DISK_HELPER:-$SCRIPT_DIR/k10-vm-rename-disks.sh}"
K10_NAMESPACE="${K10_NAMESPACE:-kasten-io}"
RESTOREPOINT_KIND="restorepoints.apps.kio.kasten.io"
VM_KIND="${VM_KIND:-virtualmachines.kubevirt.io}"
DV_KIND="${DV_KIND:-datavolumes.cdi.kubevirt.io}"
POLL_INTERVAL="${POLL_INTERVAL:-10}"
TIMEOUT="${TIMEOUT:-3600}"
DELETE_TIMEOUT="${DELETE_TIMEOUT:-600}"
PRESERVE_MAC="${PRESERVE_MAC:-}"        # empty => ask; else true/false override
LBL_APPNAME="${LBL_APPNAME:-k10.kasten.io/appName}"
LBL_APPTYPE="${LBL_APPTYPE:-k10.kasten.io/appType}"
LBL_APPTYPE_VALUE="${LBL_APPTYPE_VALUE:-virtualMachine}"

# ---- logging + temp handling ------------------------------------------------
# Colour: on when stdout is a TTY (unless NO_COLOR set), or forced with FORCE_COLOR=1.
if { [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; } || [ "${FORCE_COLOR:-}" = "1" ]; then
  C_RST=$'\033[0m'; C_INFO=$'\033[1;38;5;39m'; C_OK=$'\033[1;38;5;40m'; C_WARN=$'\033[1;38;5;172m'; C_ERR=$'\033[1;38;5;196m'
else
  C_RST=""; C_INFO=""; C_OK=""; C_WARN=""; C_ERR=""
fi
c_info(){ printf '%s[INFO]%s  %s\n' "$C_INFO" "$C_RST" "$*"; }
c_ok(){   printf '%s[ OK ]%s  %s\n' "$C_OK"   "$C_RST" "$*"; }
c_warn(){ printf '%s[WARN]%s  %s\n' "$C_WARN" "$C_RST" "$*"; }
c_err(){  printf '%s[FAIL]%s  %s\n' "$C_ERR"  "$C_RST" "$*" 1>&2; }
die(){ c_err "$*"; exit 1; }
sanitize(){ echo "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed -E 's/-+/-/g; s/^-+//; s/-+$//'; }
TAB="$(printf '\t')"
TMPFILES=()
cleanup(){ local f; for f in "${TMPFILES[@]:-}"; do [[ -n "$f" ]] && rm -f "$f" 2>/dev/null || true; done; }
trap cleanup EXIT
mktmp(){ local f; f="$(mktemp "$@")"; TMPFILES+=("$f"); printf '%s' "$f"; }

# ---- preflight --------------------------------------------------------------
command -v kubectl >/dev/null 2>&1 || die "kubectl not found in PATH."
[[ -f "$TEMPLATE_FILE" ]] || die "Template not found: $TEMPLATE_FILE (set TEMPLATE_FILE=...)."
kubectl version -o json >/dev/null 2>&1 || die "Cannot reach the cluster with kubectl."

# ---- helper: list PVCs or DataVolumes in SRC_NS matching the source VM name -
list_matching(){ # $1 = resource kind (pvc | $DV_KIND)
  kubectl get "$1" -n "$SRC_NS" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | while IFS= read -r n; do case "$n" in "$SRC_NAME"|"$SRC_NAME"-*) echo "$n";; esac; done
}

# ---- guarded destructive replace (same-NS, source present) ------------------
destructive_replace(){ # uses COLL_VM / COLL_DVS / COLL_PVCS already populated
  echo
  c_warn "=============================  DESTRUCTIVE ACTION  ============================="
  c_warn "The following will be PERMANENTLY DELETED from namespace '$SRC_NS':"
  [[ -n "$COLL_VM" ]]   && echo "        VirtualMachine : $COLL_VM"
  [[ -n "$COLL_DVS" ]]  && { echo "        DataVolumes    :"; echo "$COLL_DVS"  | sed 's/^/          - /'; }
  [[ -n "$COLL_PVCS" ]] && { echo "        PVCs           :"; echo "$COLL_PVCS" | sed 's/^/          - /'; }
  c_warn "Their data cannot be recovered except from the restore point you are restoring."
  c_warn "Anything written since that restore point will be lost."
  c_warn "==============================================================================="
  local CONF tries
  for tries in 1 2; do
    read -r -p "To confirm, type the source VM name exactly ('$SRC_NAME') [$tries/2, Enter cancels]: " CONF
    [[ -z "$CONF" ]] && { c_warn "Cancelled. No changes made."; return 1; }
    [[ "$CONF" == "$SRC_NAME" ]] && break
    if [[ "$tries" -eq 2 ]]; then c_warn "Confirmation did not match. No changes made."; return 1; fi
    c_warn "That didn't match '$SRC_NAME'. One more try (or press Enter to cancel)."
  done

  [[ -n "$COLL_VM" ]] && { c_info "Deleting VirtualMachine '$COLL_VM' ..."; kubectl delete "$VM_KIND" "$SRC_NAME" -n "$SRC_NS" --ignore-not-found; }
  local d
  if [[ -n "$COLL_DVS" ]]; then while IFS= read -r d; do [[ -n "$d" ]] && kubectl delete "$DV_KIND" "$d" -n "$SRC_NS" --ignore-not-found; done <<< "$COLL_DVS"; fi
  if [[ -n "$COLL_PVCS" ]]; then while IFS= read -r d; do [[ -n "$d" ]] && kubectl delete pvc "$d" -n "$SRC_NS" --ignore-not-found; done <<< "$COLL_PVCS"; fi

  c_info "Waiting for resources to finish terminating (timeout ${DELETE_TIMEOUT}s) ..."
  local e=0 rvm rdv rpvc
  while :; do
    rvm=""; kubectl get "$VM_KIND" "$SRC_NAME" -n "$SRC_NS" >/dev/null 2>&1 && rvm="x"
    rdv="$(list_matching "$DV_KIND")"; rpvc="$(list_matching pvc)"
    [[ -z "$rvm$rdv$rpvc" ]] && break
    [[ $e -ge $DELETE_TIMEOUT ]] && { echo; c_err "Timed out. Still present -> VM:'${rvm:-}' DV:'$(echo "$rdv"|tr '\n' ' ')' PVC:'$(echo "$rpvc"|tr '\n' ' ')'"; return 1; }
    printf '\r        waiting ... %ss' "$e"; sleep 5; e=$((e+5))
  done
  echo; c_ok "Source VM and its storage are gone. Proceeding with restore."
  return 0
}

# ---- the full restore flow (returns 0 ok, 1 abort/failure) ------------------
run_restore_flow(){
  # --- inputs (validated; re-prompt) ---
  while :; do
    read -r -p "Source VM namespace        : " SRC_NS
    [[ -n "$SRC_NS" ]] || { c_warn "A value is required."; continue; }
    kubectl get namespace "$SRC_NS" >/dev/null 2>&1 && { c_ok "Source namespace '$SRC_NS' found."; break; }
    c_warn "Namespace '$SRC_NS' not found. Please re-enter."
  done
  while :; do
    read -r -p "Source VM name             : " SRC_NAME
    [[ -n "$SRC_NAME" ]] || { c_warn "A value is required."; continue; }
    break
  done
  if kubectl get "$VM_KIND" "$SRC_NAME" -n "$SRC_NS" >/dev/null 2>&1; then
    c_ok "Source VM '$SRC_NAME' is present in '$SRC_NS'."
  else
    c_info "Source VM '$SRC_NAME' is not currently in '$SRC_NS' (expected if it was deleted after backup)."
    c_info "Its restore points will still be used if they exist."
  fi
  while :; do
    read -r -p "Destination VM namespace   : " DST_NS
    [[ -n "$DST_NS" ]] || { c_warn "A value is required."; continue; }
    if [[ "$DST_NS" == "$SRC_NS" ]]; then c_ok "Same-namespace restore selected ('$DST_NS')."; break; fi
    if kubectl get namespace "$DST_NS" >/dev/null 2>&1; then c_ok "Destination namespace '$DST_NS' exists."; break; fi
    c_warn "Destination namespace '$DST_NS' does not exist."
    read -r -p "Create it now? [y/N]: " MK_NS
    if [[ "$MK_NS" =~ ^[Yy]$ ]]; then
      kubectl create namespace "$DST_NS" && { c_ok "Created namespace '$DST_NS'."; break; }
      c_warn "Failed to create '$DST_NS' (check RBAC). Enter a different namespace."
    else c_warn "Enter a different destination namespace (or create one manually first)."; fi
  done
  while :; do
    read -r -p "Destination VM name        : " DST_NAME
    [[ -n "$DST_NAME" ]] || { c_warn "A value is required."; continue; }
    [[ "$DST_NAME" != "$SRC_NAME" ]] || { c_warn "Destination name must differ from source name. Please re-enter."; continue; }
    echo "$DST_NAME" | grep -Eq '^[a-z0-9]([-a-z0-9]*[a-z0-9])?$' || { c_warn "Name must be RFC1123 (lowercase letters, digits, '-'). Please re-enter."; continue; }
    kubectl get "$VM_KIND" "$DST_NAME" -n "$DST_NS" >/dev/null 2>&1 && { c_warn "A VM named '$DST_NAME' already exists in '$DST_NS'. Choose another."; continue; }
    c_ok "Destination VM '$DST_NAME' in '$DST_NS' is available."; break
  done

  # --- namespace decision (same vs different) ---
  if [[ "$DST_NS" == "$SRC_NS" ]]; then
    COLL_VM=""; kubectl get "$VM_KIND" "$SRC_NAME" -n "$SRC_NS" >/dev/null 2>&1 && COLL_VM="$SRC_NAME"
    COLL_DVS="$(list_matching "$DV_KIND")"
    COLL_PVCS="$(list_matching pvc)"
    if [[ -n "$COLL_VM$COLL_DVS$COLL_PVCS" ]]; then
      echo
      c_warn "Same-namespace restore, but the source VM and/or its disks still exist in '$SRC_NS':"
      [[ -n "$COLL_VM" ]]   && echo "        VirtualMachine : $COLL_VM"
      [[ -n "$COLL_DVS" ]]  && { echo "        DataVolumes    :"; echo "$COLL_DVS"  | sed 's/^/          - /'; }
      [[ -n "$COLL_PVCS" ]] && { echo "        PVCs           :"; echo "$COLL_PVCS" | sed 's/^/          - /'; }
      c_warn "'$DST_NAME' cannot coexist with these (PVC/DataVolume name collision)."
      echo   "  Options:"
      echo   "    a) Abort  - go back to the menu (recommended; inspect/clean up yourself)"
      echo   "    r) Replace - PERMANENTLY delete the above, then restore '$DST_NAME' in their place"
      read -r -p "Select [a/r, default a]: " FORK
      case "${FORK:-a}" in
        r|R) destructive_replace || { c_warn "Replace aborted. Returning to menu."; return 1; } ;;
        *)   c_info "Aborted. Nothing was changed."; return 1 ;;
      esac
    else
      echo; c_info "Same namespace '$SRC_NS'; source VM '$SRC_NAME' and its disks are absent - no collision."
      read -r -p "Proceed to restore '$DST_NAME' into '$DST_NS'? [y/N]: " GO
      [[ "$GO" =~ ^[Yy]$ ]] || { c_info "Aborted."; return 1; }
    fi
  fi

  # --- MAC address decision ---
  local pmac="$PRESERVE_MAC"
  if [[ -z "$pmac" ]]; then
    echo; c_info "Network MAC address handling:"
    echo "  1) Generate NEW MAC addresses (default; recommended for a genuinely new VM)"
    echo "  2) PRESERVE original MAC addresses"
    read -r -p "Select [1-2, default 1]: " MAC_MODE
    case "${MAC_MODE:-1}" in
      2) pmac=true; c_warn "Preserving MACs. Ensure the source VM is NOT live on the same L2 network." ;;
      *) pmac=false ;;
    esac
  fi
  c_ok "MAC handling: $( [[ "$pmac" == true ]] && echo 'preserve original' || echo 'generate new' )."

  # --- restore point wizard (VM-filtered, with retry + back) ---
  local LABEL_SELECTOR="${LBL_APPNAME}=${SRC_NAME},${LBL_APPTYPE}=${LBL_APPTYPE_VALUE}"
  load_rps(){
    RPS=()
    while IFS= read -r line; do [[ -n "$line" ]] && RPS+=("$line"); done < <(
      kubectl get "$RESTOREPOINT_KIND" -n "$SRC_NS" -l "$LABEL_SELECTOR" \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.creationTimestamp}{"\n"}{end}' 2>/dev/null \
        | sort -t"$TAB" -k2,2 || true
    )
  }
  RESTORE_POINT=""
  while [[ -z "$RESTORE_POINT" ]]; do
    load_rps
    echo; c_info "Restore-point selection for VM '${SRC_NAME}' in namespace '${SRC_NS}'."
    echo "  1) Use the LATEST restore point for this VM"
    echo "  2) Choose from the list of restore points for this VM"
    echo "  3) Manually specify a restore point name (validated)"
    echo "  b) Back to main menu"
    read -r -p "Select [1-3 or b]: " RP_MODE
    case "$RP_MODE" in
      1) [[ "${#RPS[@]}" -gt 0 ]] || { c_warn "No restore points for VM '$SRC_NAME' in '$SRC_NS'."; continue; }
         LATEST="${RPS[$(( ${#RPS[@]} - 1 ))]}"; RESTORE_POINT="${LATEST%%$TAB*}"
         c_ok "Latest restore point: $RESTORE_POINT  (${LATEST##*$TAB})" ;;
      2) [[ "${#RPS[@]}" -gt 0 ]] || { c_warn "No restore points for VM '$SRC_NAME' in '$SRC_NS'."; continue; }
         c_info "Restore points for VM '${SRC_NAME}' (newest last):"
         i=1; for line in "${RPS[@]}"; do printf "  %2d) %s\n" "$i" "$line"; i=$((i+1)); done
         read -r -p "Select [1-${#RPS[@]}] (blank to go back): " CHOICE
         [[ "$CHOICE" =~ ^[0-9]+$ && "$CHOICE" -ge 1 && "$CHOICE" -le "${#RPS[@]}" ]] || { c_warn "Invalid selection."; continue; }
         RESTORE_POINT="$(echo "${RPS[$((CHOICE-1))]}" | awk -F"$TAB" '{print $1}')"; c_ok "Using restore point: $RESTORE_POINT" ;;
      3) read -r -p "Enter restore point name (blank to go back): " RP_TRY
         [[ -n "$RP_TRY" ]] || { c_warn "Returning to menu."; continue; }
         if ! kubectl get "$RESTOREPOINT_KIND" "$RP_TRY" -n "$SRC_NS" >/dev/null 2>&1; then c_warn "Restore point '$RP_TRY' not found in '$SRC_NS'. Returning to menu."; continue; fi
         RP_APP="$(kubectl get "$RESTOREPOINT_KIND" "$RP_TRY" -n "$SRC_NS" -o jsonpath="{.metadata.labels.${LBL_APPNAME//./\\.}}" 2>/dev/null || true)"
         if [[ -n "$RP_APP" && "$RP_APP" != "$SRC_NAME" ]]; then
           c_warn "Restore point '$RP_TRY' is labelled for VM '$RP_APP', not '$SRC_NAME'."
           read -r -p "Use it anyway? [y/N]: " OK; [[ "$OK" =~ ^[Yy]$ ]] || { c_warn "Returning to menu."; continue; }
         elif [[ -z "$RP_APP" ]]; then
           c_warn "Restore point '$RP_TRY' has no VM app-name label (may be namespace-based)."
           read -r -p "Use it anyway? [y/N]: " OK; [[ "$OK" =~ ^[Yy]$ ]] || { c_warn "Returning to menu."; continue; }
         fi
         RESTORE_POINT="$RP_TRY"; c_ok "Validated restore point: $RESTORE_POINT" ;;
      b|B) c_info "Returning to main menu."; return 1 ;;
      *) c_warn "Invalid choice." ;;
    esac
  done

  # --- render + apply ephemeral TransformSet ---
  local STAMP TS_NAME RENDERED RA_FILE
  STAMP="$(date +%Y%m%d-%H%M%S)"
  TS_NAME="vmrename-$(sanitize "$SRC_NAME")-to-$(sanitize "$DST_NAME")-${STAMP}"; TS_NAME="${TS_NAME:0:63}"
  RENDERED="$(mktmp "${TMPDIR:-/tmp}/${TS_NAME}.XXXXXX")" || return 1
  RA_FILE="$(mktmp "${TMPDIR:-/tmp}/restoreaction-${STAMP}.XXXXXX")" || return 1
  sed -e "s|__TS_NAME__|${TS_NAME}|g" -e "s|__TS_NS__|${K10_NAMESPACE}|g" \
      -e "s|__SRC_NAME__|${SRC_NAME}|g" -e "s|__DST_NAME__|${DST_NAME}|g" "$TEMPLATE_FILE" > "$RENDERED"
  c_info "Rendered ephemeral TransformSet '$TS_NAME' in '$K10_NAMESPACE' (review: $RENDERED)."
  kubectl apply -f "$RENDERED"
  c_info "Waiting for TransformSet to validate ..."
  local STATE
  for _ in $(seq 1 12); do
    STATE="$(kubectl get transformset.config.kio.kasten.io "$TS_NAME" -n "$K10_NAMESPACE" -o jsonpath='{.status.validation}{.status.state}' 2>/dev/null || true)"
    [[ -z "$STATE" || "$STATE" == "Pending" ]] || break; sleep 3
  done
  case "${STATE:-}" in
    Success|Valid|"") : ;;
    *) c_warn "TransformSet status='${STATE}'. Inspect: kubectl describe transformset.config.kio.kasten.io $TS_NAME -n $K10_NAMESPACE"; c_err "TransformSet did not validate."; return 1 ;;
  esac
  c_ok "TransformSet is valid."

  # --- create RestoreAction (in target NS; ref nested under transforms[0]) ---
  cat > "$RA_FILE" <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: RestoreAction
metadata:
  generateName: restore-${SRC_NAME}-as-${DST_NAME}-
  namespace: ${DST_NS}
spec:
  subject:
    apiVersion: apps.kio.kasten.io/v1alpha1
    kind: RestorePoint
    name: ${RESTORE_POINT}
    namespace: ${SRC_NS}
  targetNamespace: ${DST_NS}
  preserveVMMacAddresses: ${pmac}
  transforms:
  - json: []
    transformSetRef:
      name: ${TS_NAME}
      namespace: ${K10_NAMESPACE}
EOF
  c_info "Creating RestoreAction in target namespace '$DST_NS' ..."
  local CREATE_ERR RA
  CREATE_ERR="$(mktmp "${TMPDIR:-/tmp}/ra-err.XXXXXX")"
  if RA="$(kubectl create --validate=false -n "$DST_NS" -o name -f "$RA_FILE" 2>"$CREATE_ERR")"; then
    c_ok "Created: $RA"
  else
    local DEBUG_RA="./restoreaction-debug-${STAMP}.yaml"; cp "$RA_FILE" "$DEBUG_RA" 2>/dev/null || true
    c_err "RestoreAction creation failed. kubectl said:"; sed 's/^/        /' "$CREATE_ERR" 1>&2
    echo; c_warn "Submitted manifest saved to: $DEBUG_RA"
    c_warn "Ephemeral TransformSet '$TS_NAME' kept for inspection."
    echo   "  Reproduce: kubectl create --validate=false -n $DST_NS -f $DEBUG_RA --dry-run=server"
    echo   "  Cleanup:   kubectl delete transformset.config.kio.kasten.io $TS_NAME -n $K10_NAMESPACE; rm -f $DEBUG_RA"
    return 1
  fi

  # --- poll ---
  c_info "Watching restore (interval ${POLL_INTERVAL}s, timeout ${TIMEOUT}s) ..."
  local ELAPSED=0 FINAL_STATE="" PROG
  while :; do
    STATE="$(kubectl get "$RA" -n "$DST_NS" -o jsonpath='{.status.state}' 2>/dev/null || true)"
    PROG="$(kubectl get "$RA" -n "$DST_NS" -o jsonpath='{.status.progress}' 2>/dev/null || true)"
    printf '\r       state=%-12s progress=%-4s elapsed=%ss   ' "${STATE:-?}" "${PROG:-0}" "$ELAPSED"
    case "$STATE" in Complete|Completed) FINAL_STATE="success"; break ;; Failed|Cancelled) FINAL_STATE="failed"; break ;; esac
    [[ "$ELAPSED" -ge "$TIMEOUT" ]] && { FINAL_STATE="timeout"; break; }
    sleep "$POLL_INTERVAL"; ELAPSED=$((ELAPSED+POLL_INTERVAL))
  done; echo

  if [[ "$FINAL_STATE" != "success" ]]; then
    c_err "Restore did not succeed (state: ${FINAL_STATE})."
    c_warn "Ephemeral TransformSet '$TS_NAME' and the RestoreAction were KEPT for debugging:"
    echo   "  kubectl describe $RA -n $DST_NS"
    echo   "  kubectl get $RA -n $DST_NS -o jsonpath='{.status.error}{\"\\n\"}'"
    echo   "  kubectl get transformset.config.kio.kasten.io $TS_NAME -n $K10_NAMESPACE -o yaml"
    return 1
  fi
  if ! kubectl get "$VM_KIND" "$DST_NAME" -n "$DST_NS" >/dev/null 2>&1; then
    c_warn "Restore reported Complete, but no VM named '$DST_NAME' exists in '$DST_NS'."
    kubectl get "$VM_KIND" -n "$DST_NS" 2>/dev/null | sed 's/^/        /' || true
    c_warn "Ephemeral TransformSet '$TS_NAME' KEPT for inspection."
    return 1
  fi
  c_ok "Restore complete. VM '$DST_NAME' is present in namespace '$DST_NS'."
  c_info "Deleting ephemeral TransformSet '$TS_NAME' ..."
  kubectl delete transformset.config.kio.kasten.io "$TS_NAME" -n "$K10_NAMESPACE" --ignore-not-found
  c_ok "TransformSet cleaned up. Foundational template left untouched."

  # --- optional disk rename (cosmetic; transparent about cost) ---
  echo
  c_info "The VM has been restored under its new name. Its disks currently keep the ORIGINAL"
  c_info "names ('${SRC_NAME}-*'). Renaming them to '${DST_NAME}-*' is COSMETIC only - the VM is"
  c_info "fully functional either way. The rename stops the VM briefly and clones each disk one"
  c_info "at a time (a TEMPORARY spike of about one disk's storage per clone), then restarts it."
  read -r -p "Rename the disks to match the new VM name? [y/N]: " DO_DISKS
  if [[ "$DO_DISKS" =~ ^[Yy]$ ]]; then
    if [[ ! -f "$DISK_HELPER" ]]; then
      c_warn "Disk-rename helper not found at: $DISK_HELPER"
      echo   "  Run later: RD_NS=$DST_NS RD_VM=$DST_NAME RD_OLD_PREFIX=$SRC_NAME RD_NEW_PREFIX=$DST_NAME bash /path/to/k10-vm-rename-disks.sh"
    else
      read -r -p "Dry-run first (preview, then offer to run for real)? [y/N]: " DR; DR=$([[ "$DR" =~ ^[Yy]$ ]] && echo true || echo false)
      read -r -p "Also clear firmware UUID for a fresh hardware identity? [y/N]: " FW; FW=$([[ "$FW" =~ ^[Yy]$ ]] && echo true || echo false)
      c_info "Launching disk rename ..."
      RD_NS="$DST_NS" RD_VM="$DST_NAME" RD_OLD_PREFIX="$SRC_NAME" RD_NEW_PREFIX="$DST_NAME" \
        DRY_RUN="$DR" CLEAR_FW_UUID="$FW" bash "$DISK_HELPER" || c_warn "Disk rename step reported a problem; the VM restore itself is intact."
    fi
  else
    c_info "Leaving disks with their original names. The VM is fully functional."
  fi

  echo
  c_ok "Restore finished for '$DST_NAME' in '$DST_NS'."
  c_info "Verify: kubectl get vm,dv,pvc -n $DST_NS"
  c_warn "Reminder: the guest OS is reproduced AS-IS. To make it a genuinely new machine,"
  c_warn "reconfigure the guest (hostname, machine-id, SSH host keys, ...) with Ansible/Puppet/Chef."
  return 0
}

# ---- top-level scenario menu (with Exit) ------------------------------------
while :; do
  echo
  c_info "Veeam Kasten :: KubeVirt VM restore-with-rename"
  echo   "-----------------------------------------------"
  echo   "  1) Restore a VM under a new name (same or different namespace)"
  echo   "  2) Exit"
  read -r -p "Select [1-2]: " TOP
  case "$TOP" in
    1) run_restore_flow || true ;;
    2|q|Q|exit|"") c_info "Goodbye."; exit 0 ;;
    *) c_warn "Invalid choice." ;;
  esac
done
