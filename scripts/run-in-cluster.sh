#!/usr/bin/env bash
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

require_command kubectl
require_command helm
"${ROOT_DIR}/scripts/create-loadtest-secret.sh"

agent_count="${AGENTS:-1}"
run_id="$(date -u +%Y%m%d%H%M%S)"

helm_args=(
  --namespace "${NAMESPACE}"
  --set-string runId="${run_id}"
  --set-string agentCount="${agent_count}"
)

# Everything the report generator needs lands in results/<run_id>/: the
# per-agent k6 logs and metric streams (the pods TTL-clean after 1h, so
# capture them here), plus the monitor CSV if it is running.
run_dir="${ROOT_DIR}/results/${run_id}"
mkdir -p "${run_dir}"

# Run metadata (auditability): every resolved variable that defines the
# run, plus the cluster context and the per-agent exit codes.
{
  echo "{"
  echo "  \"run_id\": \"${run_id}\","
  echo "  \"profile\": \"${PROFILE:-<none, .env only>}\","
  echo "  \"timestamp_utc\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\","
  for v in AGENTS RATE DURATION WARMUP PRE_ALLOCATED_VUS MAX_VUS \
           CLIENT_ID CLIENT_AUTH_METHOD SUBJECT_ISSUER SUBJECT_AUDIENCE SUBJECT_USER_COUNT \
           SUBJECT_TOKEN_LIFETIME PER_AGENT_CLIENTS NAMESPACE PF_RELEASE LOADTEST_RELEASE; do
    [[ -n "${!v:-}" ]] && printf '  "%s": "%s",\n' "${v}" "${!v}"
  done
  echo "  \"artifact_schema_version\": 2,"
  echo "  \"k6_image\": \"$(helm -n "${NAMESPACE}" get values "${LOADTEST_RELEASE}" -a 2>/dev/null | grep -oE 'repository: .*|tag: .*' | tr -d ' ' | paste -sd':' - | head -1 || echo unknown)\","
  echo "  \"nodes\": ["
  kubectl get nodes -o json 2>/dev/null | python3 -c "
import json, sys
for n in json.load(sys.stdin)['items']:
    print('    ' + json.dumps({'name': n['metadata']['name'], 'instance_type': n['metadata']['labels'].get('beta.kubernetes.io/instance-type', '?'), 'allocatable_cpu': n['status']['allocatable']['cpu']}) + ',')
" 2>/dev/null || true
  echo "  ],"
  echo "  \"engine_pods\": ["
  kubectl -n "${NAMESPACE}" get pods -l "app.kubernetes.io/instance=${PF_RELEASE},app.kubernetes.io/name=pingfederate-engine" -o json 2>/dev/null | python3 -c "
import json, sys
for p in json.load(sys.stdin)['items']:
    print('    ' + json.dumps({'name': p['metadata']['name'], 'node': p['spec']['nodeName'], 'started': p['status']['startTime']}) + ',')
" 2>/dev/null || true
  echo "  ]"
  echo "}"
} > "${run_dir}/env.json"
# Strip trailing commas before '}' or ']' (the looped printf emits trailing commas).
python3 -c 'import re,sys; p=sys.argv[1]; t=open(p).read(); open(p,"w").write(re.sub(r",(\s*[}\]])", lambda m: m.group(1), t))' "${run_dir}/env.json"

helm uninstall "${LOADTEST_RELEASE}" --namespace "${NAMESPACE}" >/dev/null 2>&1 || true
helm install "${LOADTEST_RELEASE}" "${ROOT_DIR}/helm/loadtest" "${helm_args[@]}"

job_name="${LOADTEST_RELEASE}-${run_id}"
echo "Following ${job_name}."
kubectl -n "${NAMESPACE}" wait --for=condition=Ready pod \
  -l "job-name=${job_name}" --timeout=5m

# In-run sampler: while the agents drive load, sample kubectl top every 15 s
# into usage-during-run.txt (engine pods + generators). This is the CPU/memory
# evidence the report consumes; it exists only while this loop runs.
(
  while kubectl -n "${NAMESPACE}" get pod -l "job-name=${job_name}" >/dev/null 2>&1; do
    ts="$(date -u +%H:%M:%S)"
    engines="$(kubectl -n "${NAMESPACE}" top pods -l "app.kubernetes.io/instance=${PF_RELEASE},app.kubernetes.io/name=pingfederate-engine" --no-headers 2>/dev/null | awk -v ts="$ts" '{print "engines: " ts " " $0}')"
    agents="$(kubectl -n "${NAMESPACE}" top pods -l "job-name=${job_name}" --no-headers 2>/dev/null | awk -v ts="$ts" '{print "agents: " ts " " $0}')"
    [[ -n "${engines}${agents}" ]] && printf '%s\n%s\n' "${engines}" "${agents}" >> "${run_dir}/usage-during-run.txt"
    sleep 15
  done
) &
sampler_pid=$!

# Results collection happens AFTER the load completes: the k6 container holds
# its pod alive for COLLECT_GRACE_SECONDS after k6 exits (see job.yaml), and
# writes two sentinel files on exit — the NDJSON stream and the structured
# --summary-export JSON are complete and flushed when /out/k6-exit-code
# exists. The collector copies per-agent artifacts when the sentinel appears;
# no log grepping, no mid-run snapshot race.
echo "Waiting for load to finish (${agent_count} agents)..."
collected="$(mktemp)"
collection_incomplete=0
deadline=$((SECONDS + 1200))
while [[ ${SECONDS} -lt ${deadline} ]]; do
  all_done=1
  for i in $(seq 0 $((agent_count - 1))); do
    grep -qx "${i}" "${collected}" 2>/dev/null && continue
    pod="$(kubectl -n "${NAMESPACE}" get pods -l "job-name=${job_name}" \
      -o jsonpath="{range .items[?(@.metadata.annotations['batch\.kubernetes\.io/job-completion-index']=='${i}')]}{.metadata.name}{end}" 2>/dev/null)"
    if [[ -z "${pod}" ]]; then
      all_done=0
      continue
    fi
    if kubectl -n "${NAMESPACE}" exec "${pod}" -c k6 -- sh -c 'test -f /out/k6-exit-code' 2>/dev/null; then
      ok=1
      kubectl -n "${NAMESPACE}" cp "${pod}:/out/k6.json" "${run_dir}/agent-${i}-metrics.json" -c k6 >/dev/null 2>&1 || ok=0
      kubectl -n "${NAMESPACE}" cp "${pod}:/out/summary.json" "${run_dir}/agent-${i}-summary.json" -c k6 >/dev/null 2>&1 || ok=0
      kubectl -n "${NAMESPACE}" cp "${pod}:/out/k6-exit-code" "${run_dir}/agent-${i}-exit-code" -c k6 >/dev/null 2>&1 || ok=0
      kubectl -n "${NAMESPACE}" logs "${pod}" -c k6 > "${run_dir}/agent-${i}.log" 2>/dev/null || true
      if [[ "${ok}" -eq 1 ]]; then
        echo "${i}" >> "${collected}"
      else
        all_done=0
      fi
    else
      all_done=0
    fi
  done
  [[ "${all_done}" -eq 1 ]] && break
  sleep 5
done
for i in $(seq 0 $((agent_count - 1))); do
  grep -qx "${i}" "${collected}" 2>/dev/null || {
    echo "WARNING: agent ${i} results were not collected." >&2
    collection_incomplete=1
  }
done
# env.json gains the collector's own flag + the per-agent exit codes verbatim.
python3 - "${run_dir}/env.json" "${run_dir}" "${agent_count}" "${collection_incomplete}" <<'PYEOF2'
import json, sys
from pathlib import Path
env_path, run_dir, count, incomplete = Path(sys.argv[1]), Path(sys.argv[2]), int(sys.argv[3]), sys.argv[4] == '1'
env = json.loads(env_path.read_text())
codes = {}
for i in range(count):
    p = run_dir / f'agent-{i}-exit-code'
    if p.exists():
        try:
            codes[f'agent-{i}'] = int(p.read_text().strip())
        except ValueError:
            codes[f'agent-{i}'] = None
    else:
        codes[f'agent-{i}'] = None
env['agent_exit_codes'] = codes
env['collection_incomplete'] = incomplete
env_path.write_text(json.dumps(env, indent=2))
PYEOF2
rm -f "${collected}"

kill "${sampler_pid}" 2>/dev/null || true

# Wait for the Job to reach a terminal condition (succeeded check races the
# Job controller otherwise).
kubectl -n "${NAMESPACE}" wait --for=condition=complete "job/${job_name}" --timeout=2m 2>/dev/null \
  || kubectl -n "${NAMESPACE}" wait --for=condition=failed "job/${job_name}" --timeout=5s 2>/dev/null || true

kubectl -n "${NAMESPACE}" get "job/${job_name}" -o wide > "${run_dir}/job.txt" 2>&1 || true
echo "Results saved: ${run_dir}/"
echo "Generate the dashboard with: python3 scripts/generate-report.py ${run_id}"