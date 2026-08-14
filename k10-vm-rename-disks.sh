#!/usr/bin/env bash
# =============================================================================
# k10-vm-rename-disks.sh
# -----------------------------------------------------------------------------
# Post-restore disk rename (clone & swap) for a KubeVirt / OpenShift
# Virtualization VM. Run AFTER a VM has been restored under its new name with
# disks still carrying their original names (the VM-only rename restore).
#
# For each PVC-backed disk, ONE AT A TIME (to cap peak storage at ~one disk):
#   1. CDI-clone  old-pvc  ->  new-pvc   (smart/snapshot clone if supported)
#   2. repoint the VM volume at new-pvc and drop the old dataVolumeTemplate
#   3. delete the old DataVolume/PVC
# then start the VM.
#
# Works for BOTH local-snapshot and exported restore points: it clones the
# already-restored in-cluster PVCs, so Kasten's restore path is irrelevant.
#
# Can be run STANDALONE (interactive prompts) or INVOKED by the restore script
# via RD_* environment variables (non-interactive input, still shows a plan
# and asks for final confirmation unless ASSUME_YES=true).
#
# Requirements: bash 3.2+, kubectl, python3, CDI (OpenShift Virtualization).
# virtctl is used if present, otherwise run state is toggled via kubectl.
# =============================================================================
set -euo pipefail

VM_KIND="${VM_KIND:-virtualmachines.kubevirt.io}"
DV_KIND="${DV_KIND:-datavolumes.cdi.kubevirt.io}"
START_AFTER="${START_AFTER:-true}"
CLEAR_FW_UUID="${CLEAR_FW_UUID:-false}"
DRY_RUN="${DRY_RUN:-false}"
ASSUME_YES="${ASSUME_YES:-false}"
CLONE_TIMEOUT="${CLONE_TIMEOUT:-1800}"
STATE_TIMEOUT="${STATE_TIMEOUT:-300}"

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
run(){ if [[ "$DRY_RUN" == "true" ]]; then echo "    DRY-RUN> $*"; else eval "$@"; fi; }

command -v kubectl >/dev/null 2>&1 || die "kubectl not found."
command -v python3 >/dev/null 2>&1 || die "python3 not found (needed to edit the VM spec safely)."
kubectl version -o json >/dev/null 2>&1 || die "cannot reach cluster."
HAVE_VIRTCTL=false; command -v virtctl >/dev/null 2>&1 && HAVE_VIRTCTL=true

echo; c_info "KubeVirt VM disk rename (clone & swap, one disk at a time)"
echo "----------------------------------------------------------"

# ---- inputs: from RD_* env (invoked mode) or prompts (standalone) -----------
NS="${RD_NS:-}"; VM="${RD_VM:-}"; OLD_PREFIX="${RD_OLD_PREFIX:-}"; NEW_PREFIX="${RD_NEW_PREFIX:-}"
[[ -n "$NS" ]] || read -r -p "VM namespace                 : " NS
kubectl get ns "$NS" >/dev/null 2>&1 || die "namespace '$NS' not found."
[[ -n "$VM" ]] || read -r -p "VM name (current)            : " VM
kubectl get "$VM_KIND" "$VM" -n "$NS" >/dev/null 2>&1 || die "VM '$VM' not found in '$NS'."
[[ -n "$OLD_PREFIX" ]] || read -r -p "Old disk name prefix         : " OLD_PREFIX
[[ -n "$OLD_PREFIX" ]] || die "old prefix required."
if [[ -z "$NEW_PREFIX" ]]; then read -r -p "New disk name prefix [${VM}] : " NEW_PREFIX; NEW_PREFIX="${NEW_PREFIX:-$VM}"; fi
[[ "$NEW_PREFIX" != "$OLD_PREFIX" ]] || die "new prefix must differ from old."

# ---- python helper that rewrites the VM spec --------------------------------
PYPATCH="$(mktemp "${TMPDIR:-/tmp}/vmpatch.XXXXXX.py")"
trap 'rm -f "$PYPATCH"' EXIT
cat > "$PYPATCH" <<'PY'
import sys, json
old, new, clear_fw = sys.argv[1], sys.argv[2], (sys.argv[3] == "true")
vm = json.load(sys.stdin)
spec = vm.get("spec", {})
tmpl = spec.get("template", {}).get("spec", {})
changed = False
for v in tmpl.get("volumes", []):
    dv = v.get("dataVolume")
    if dv and dv.get("name") == old:
        dv["name"] = new; changed = True
    pvc = v.get("persistentVolumeClaim")
    if pvc and pvc.get("claimName") == old:
        pvc["claimName"] = new; changed = True
dvts = spec.get("dataVolumeTemplates")
if dvts:
    spec["dataVolumeTemplates"] = [t for t in dvts if t.get("metadata", {}).get("name") != old]
if clear_fw:
    tmpl.get("domain", {}).get("firmware", {}).pop("uuid", None)
vm.get("metadata", {}).pop("managedFields", None)
if not changed:
    sys.stderr.write("no-volume-match\n"); sys.exit(2)
json.dump(vm, sys.stdout)
PY

# ---- discover PVC-backed disks and build the plan ---------------------------
c_info "Inspecting VM '$VM' volumes ..."
DISKS_RAW="$(kubectl get "$VM_KIND" "$VM" -n "$NS" -o json | python3 -c '
import sys, json
vm = json.load(sys.stdin)
for v in vm.get("spec", {}).get("template", {}).get("spec", {}).get("volumes", []):
    dv = v.get("dataVolume"); pvc = v.get("persistentVolumeClaim")
    if dv and dv.get("name"): print("%s\t%s" % (v.get("name",""), dv["name"]))
    elif pvc and pvc.get("claimName"): print("%s\t%s" % (v.get("name",""), pvc["claimName"]))
')"

TAB="$(printf '\t')"
PLAN=()
while IFS="$TAB" read -r vname oldpvc; do
  [[ -n "$oldpvc" ]] || continue
  case "$oldpvc" in
    "$OLD_PREFIX"*) newpvc="${NEW_PREFIX}${oldpvc#$OLD_PREFIX}" ;;
    *) c_warn "Disk '$oldpvc' (volume '$vname') doesn't start with '$OLD_PREFIX' - SKIPPED."; continue ;;
  esac
  PLAN+=("${oldpvc}${TAB}${newpvc}")
done <<< "$DISKS_RAW"
[[ "${#PLAN[@]}" -gt 0 ]] || die "No PVC-backed disks matched prefix '$OLD_PREFIX'. Nothing to do."

echo; c_info "Rename plan (each processed fully before the next):"
for e in "${PLAN[@]}"; do printf "    %-42s ->  %s\n" "${e%%$TAB*}" "${e##*$TAB}"; done
echo   "    The VM will be STOPPED, then $( [[ "$START_AFTER" == true ]] && echo STARTED || echo left stopped )."
echo   "    Peak extra storage is ~ONE disk (old + its clone coexist only during a step)."
[[ "$CLEAR_FW_UUID" == true ]] && echo "    Firmware UUID will be CLEARED (fresh hardware identity)."
[[ "$DRY_RUN" == true ]] && c_warn "DRY-RUN: no changes will be made."
if [[ "$ASSUME_YES" != true ]]; then
  read -r -p "Proceed? [y/N]: " OK; [[ "$OK" =~ ^[Yy]$ ]] || die "Aborted."
fi

# ---- helpers ----------------------------------------------------------------
vm_runstrategy(){ kubectl get "$VM_KIND" "$VM" -n "$NS" -o jsonpath='{.spec.runStrategy}' 2>/dev/null || true; }
stop_vm(){
  c_info "Stopping VM '$VM' ..."
  if [[ "$HAVE_VIRTCTL" == true ]]; then run "virtctl stop '$VM' -n '$NS' || true"
  elif vm_runstrategy | grep -q .; then run "kubectl patch '$VM_KIND' '$VM' -n '$NS' --type merge -p '{\"spec\":{\"runStrategy\":\"Halted\"}}'"
  else run "kubectl patch '$VM_KIND' '$VM' -n '$NS' --type merge -p '{\"spec\":{\"running\":false}}'"; fi
  [[ "$DRY_RUN" == true ]] && return 0
  local e=0
  until [[ "$(kubectl get "$VM_KIND" "$VM" -n "$NS" -o jsonpath='{.status.printableStatus}' 2>/dev/null)" == "Stopped" ]]; do
    [[ $e -ge $STATE_TIMEOUT ]] && die "VM did not reach Stopped within ${STATE_TIMEOUT}s."
    sleep 5; e=$((e+5))
  done
  c_ok "VM is stopped."
}
start_vm(){
  c_info "Starting VM '$VM' ..."
  if [[ "$HAVE_VIRTCTL" == true ]]; then run "virtctl start '$VM' -n '$NS' || true"
  elif vm_runstrategy | grep -q .; then run "kubectl patch '$VM_KIND' '$VM' -n '$NS' --type merge -p '{\"spec\":{\"runStrategy\":\"Always\"}}'"
  else run "kubectl patch '$VM_KIND' '$VM' -n '$NS' --type merge -p '{\"spec\":{\"running\":true}}'"; fi
}
clone_pvc(){ # $1 old  $2 new
  local old="$1" new="$2" sc size vmode amodes am_yaml="" m f e=0 ph
  sc="$(kubectl get pvc "$old" -n "$NS" -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)"
  size="$(kubectl get pvc "$old" -n "$NS" -o jsonpath='{.spec.resources.requests.storage}')"
  vmode="$(kubectl get pvc "$old" -n "$NS" -o jsonpath='{.spec.volumeMode}')"
  amodes="$(kubectl get pvc "$old" -n "$NS" -o jsonpath='{range .spec.accessModes[*]}{@}{"\n"}{end}')"
  while IFS= read -r m; do [[ -n "$m" ]] && am_yaml="${am_yaml}      - ${m}"$'\n'; done <<< "$amodes"
  c_info "  Cloning '$old' -> '$new' (sc=${sc:-default}, mode=$vmode, size=$size) ..."
  f="$(mktemp "${TMPDIR:-/tmp}/dv-${new}.XXXXXX.yaml")"
  {
    echo "apiVersion: cdi.kubevirt.io/v1beta1"
    echo "kind: DataVolume"
    echo "metadata:"
    echo "  name: ${new}"
    echo "  namespace: ${NS}"
    echo "spec:"
    echo "  source:"
    echo "    pvc:"
    echo "      namespace: ${NS}"
    echo "      name: ${old}"
    echo "  storage:"
    echo "    accessModes:"
    printf '%s' "$am_yaml"
    echo "    volumeMode: ${vmode}"
    [[ -n "$sc" ]] && echo "    storageClassName: ${sc}"
    echo "    resources:"
    echo "      requests:"
    echo "        storage: ${size}"
  } > "$f"
  run "kubectl apply -f '$f'"; rm -f "$f"
  [[ "$DRY_RUN" == true ]] && return 0
  while :; do
    ph="$(kubectl get "$DV_KIND" "$new" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [[ "$ph" == "Succeeded" ]] && break
    [[ "$ph" == "Failed" ]] && die "Clone of '$old' failed (DataVolume phase=Failed)."
    [[ $e -ge $CLONE_TIMEOUT ]] && die "Clone of '$old' timed out (last phase='${ph:-?}')."
    printf '\r        clone phase=%-28s %ss' "${ph:-Pending}" "$e"; sleep 10; e=$((e+10))
  done; echo
  c_ok "  Clone '$new' Succeeded."
}
repoint_vm(){ # $1 old  $2 new
  c_info "  Repointing VM volume '$1' -> '$2' (and dropping its dataVolumeTemplate) ..."
  if [[ "$DRY_RUN" == true ]]; then echo "    DRY-RUN> patch VM $VM: $1 -> $2"; return 0; fi
  local out
  out="$(kubectl get "$VM_KIND" "$VM" -n "$NS" -o json | python3 "$PYPATCH" "$1" "$2" "$CLEAR_FW_UUID")" \
    || die "VM spec patch failed for '$1' (no matching volume?)."
  echo "$out" | kubectl replace -f - >/dev/null || die "kubectl replace of VM failed for '$1'."
  c_ok "  VM now references '$2'."
}
delete_old(){ # $1 old
  c_info "  Deleting old disk '$1' ..."
  if kubectl get "$DV_KIND" "$1" -n "$NS" >/dev/null 2>&1; then run "kubectl delete '$DV_KIND' '$1' -n '$NS' --ignore-not-found"
  else run "kubectl delete pvc '$1' -n '$NS' --ignore-not-found"; fi
  c_ok "  Removed '$1'."
}

# ---- execute ----------------------------------------------------------------
run_plan(){
  stop_vm
  local i=0 e o n
  for e in "${PLAN[@]}"; do
    i=$((i+1)); o="${e%%$TAB*}"; n="${e##*$TAB}"
    echo; c_info "[$i/${#PLAN[@]}] $o -> $n"
    clone_pvc "$o" "$n"
    repoint_vm "$o" "$n"
    delete_old "$o"
  done
  echo
  [[ "$START_AFTER" == true ]] && start_vm || c_warn "VM left stopped (START_AFTER=false)."
}

run_plan

# A dry-run is a PREVIEW: offer to execute the same plan for real.
if [[ "$DRY_RUN" == "true" ]]; then
  echo
  c_info "Dry-run complete - nothing was changed."
  read -r -p "Execute this disk rename for REAL now? [y/N]: " GO
  if [[ "$GO" =~ ^[Yy]$ ]]; then
    DRY_RUN=false
    echo; c_info "Executing for real ..."
    run_plan
  else
    c_info "No changes made. Re-run later (DRY_RUN=false) when you're ready."
    exit 0
  fi
fi

echo
c_ok "Done. VM '$VM' now uses '${NEW_PREFIX}'-named disks."
c_info "Verify:  kubectl get vm,dv,pvc -n $NS"
