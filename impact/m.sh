#!/usr/bin/env bash
set -euo pipefail

out_dir="${M_OUT_DIR:?}"
results="$out_dir/results.jsonl"
mkdir -p "$out_dir/logs" "$out_dir/state"

root_majmin="$(findmnt --noheadings --first-only --output MAJ:MIN --target /)"
root_sys="$(readlink -f "/sys/dev/block/${root_majmin// /}")"
if [[ -e "$root_sys/partition" ]]; then disk_sys="$(dirname "$root_sys")"; else disk_sys="$root_sys"; fi

now_us() { printf '%s' "${EPOCHREALTIME/[.,]/}"; }

snapshot() {
    local -a f
    read -r -a f <"$disk_sys/stat"
    local used inodes
    used="$(df --output=used --block-size=1K / | tail -n 1 | tr -d ' ')"
    inodes="$(df --output=iused / | tail -n 1 | tr -d ' ')"
    printf '%s %s %s %s %s %s\n' "$(now_us)" "${f[11]}" "${f[13]}" "${f[14]}" "$used" "$inodes"
}

root_discard() {
    if findmnt --noheadings --first-only --output OPTIONS --target / | tr ',' '\n' | grep --quiet --line-regexp discard; then echo on; else echo off; fi
}

emit_step() {
    local workload="$1" step="$2" status="$3" before="$4" after="$5" state="$6"
    local -a b a
    read -r -a b <<<"$before"
    read -r -a a <<<"$after"
    jq --null-input --compact-output \
        --arg label "${M_LABEL:-}" --arg mode "${M_MODE:-}" --arg rep "${M_REP:-}" --arg job "${M_JOB:-}" \
        --arg run_id "${GITHUB_RUN_ID:-}" --arg run_attempt "${GITHUB_RUN_ATTEMPT:-}" \
        --arg workload "$workload" --arg step "$step" --arg status "$status" --arg discard "$state" \
        --argjson wall_ms "$(((a[0] - b[0]) / 1000))" \
        --argjson discard_ios "$((a[1] - b[1]))" \
        --argjson discard_mib "$(((a[2] - b[2]) / 2048))" \
        --argjson discard_ms "$((a[3] - b[3]))" \
        --argjson freed_kib "$((b[4] - a[4]))" \
        --argjson freed_inodes "$((b[5] - a[5]))" \
        --argjson start_us "${b[0]}" \
        '{type: "step", label: $label, mode: $mode, rep: $rep, job: $job, run_id: $run_id, run_attempt: $run_attempt,
          workload: $workload, step: $step, status: $status, discard: $discard, start_us: $start_us, wall_ms: $wall_ms,
          discard_ios: $discard_ios, discard_mib: $discard_mib, discard_ms: $discard_ms,
          freed_kib: $freed_kib, freed_inodes: $freed_inodes}' | tee -a "$results"
}

read_file() { cat "$1" 2>/dev/null || true; }

cmd="${1:?usage: m.sh info|setmode|run|begin|end}"
shift
case "$cmd" in
    info)
        disk_model="$(read_file "$disk_sys/device/model" | xargs || true)"
        slaves=""
        for s in "$disk_sys"/slaves/*; do
            [[ -e "$s" ]] || continue
            s="$(readlink -f "$s")"
            [[ -e "$s/partition" ]] && s="$(dirname "$s")"
            slaves+="${slaves:+ + }$(basename "$s") ($(read_file "$s/device/model" | xargs))"
        done
        [[ -n "$slaves" ]] && disk_model="device-mapper on $slaves"
        vm_size="$(curl --silent --fail --max-time 2 --noproxy '*' --header 'Metadata: true' \
            'http://169.254.169.254/metadata/instance/compute/vmSize?api-version=2021-02-01&format=text' 2>/dev/null || true)"
        jq --null-input --compact-output \
            --arg label "${M_LABEL:-}" --arg mode "${M_MODE:-}" --arg rep "${M_REP:-}" --arg job "${M_JOB:-}" \
            --arg run_id "${GITHUB_RUN_ID:-}" \
            --arg sys_vendor "$(read_file /sys/class/dmi/id/sys_vendor | xargs)" \
            --arg product "$(read_file /sys/class/dmi/id/product_name | xargs)" \
            --arg vm_size "$vm_size" \
            --arg disk "$(basename "$disk_sys")" --arg disk_model "$disk_model" \
            --arg discard_max_bytes "$(read_file "$disk_sys/queue/discard_max_bytes" | xargs)" \
            --arg kernel "$(uname -r)" --arg arch "$(uname -m)" \
            --arg image_os "${ImageOS:-}" --arg image_version "${ImageVersion:-}" \
            --arg cpus "$(nproc)" \
            --arg root_options "$(findmnt --noheadings --first-only --output OPTIONS --target /)" \
            --arg docker_root_mount "$(findmnt --noheadings --first-only --output TARGET --target /var/lib/docker 2>/dev/null || true)" \
            '{type: "info", label: $label, mode: $mode, rep: $rep, job: $job, run_id: $run_id, sys_vendor: $sys_vendor,
              product: $product, vm_size: $vm_size, disk: $disk, disk_model: $disk_model,
              discard_max_bytes: $discard_max_bytes, kernel: $kernel, arch: $arch, image_os: $image_os,
              image_version: $image_version, cpus: $cpus, root_options: $root_options, docker_root_mount: $docker_root_mount}' |
            tee -a "$results"
        ;;
    setmode)
        mode="${1:?}"
        if [[ "$mode" == nodiscard ]]; then
            sudo mount --options remount,nodiscard /
            [[ "$(root_discard)" == off ]] || { echo "remount,nodiscard did not take effect" >&2; exit 1; }
        else
            [[ "$(root_discard)" == on ]] || { echo "/ is not mounted with discard" >&2; exit 1; }
        fi
        findmnt --target / --output SOURCE,FSTYPE,OPTIONS
        ;;
    begin)
        snapshot >"$out_dir/state/$1.$2"
        root_discard >"$out_dir/state/$1.$2.discard"
        ;;
    end)
        workload="$1" step="$2" status="$3"
        after="$(snapshot)"
        emit_step "$workload" "$step" "$status" "$(cat "$out_dir/state/$workload.$step")" "$after" "$(cat "$out_dir/state/$workload.$step.discard")"
        ;;
    run)
        workload="$1" step="$2"
        shift 2
        [[ "${1:-}" == -- ]] && shift
        log="$out_dir/logs/$workload.$step.log"
        state="$(root_discard)"
        before="$(snapshot)"
        set +e
        "$@" >"$log" 2>&1
        status=$?
        set -e
        after="$(snapshot)"
        tail -n 40 "$log"
        emit_step "$workload" "$step" "$status" "$before" "$after" "$state"
        ;;
    *)
        echo "unknown command $cmd" >&2
        exit 2
        ;;
esac
