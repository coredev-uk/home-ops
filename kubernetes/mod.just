set default-list
set default-script
set quiet
set script-interpreter := ['bash', '-euo', 'pipefail']
set shell := ['bash', '-euo', 'pipefail', '-c']

[doc('Apply local Flux Kustomization')]
apply-ks ns ks:
    just kube render-local-ks "{{ ns }}" "{{ ks }}" | kubectl apply --server-side --force-conflicts --field-manager=kustomize-controller -f -

[doc('Browse a PVC')]
browse-pvc ns claim:
    kubectl run -n {{ ns }} browse-pvc-{{ claim }} -it --rm --restart=Never \
        --image=mirror.gcr.io/alpine:latest \
        --overrides='{"spec":{"containers":[{"name":"browse-pvc-{{ claim }}","image":"mirror.gcr.io/alpine:latest","stdin":true,"tty":true,"command":["/bin/sh"],"workingDir":"/mnt","volumeMounts":[{"mountPath":"/mnt","name":"data"}]}],"volumes":[{"name":"data","persistentVolumeClaim":{"claimName":"{{ claim }}"}}]}}'

[doc('Debug a node')]
debug-node node:
    trap 'kubectl delete pod -n default -l app.kubernetes.io/managed-by=kubectl-debug --field-selector spec.nodeName={{ node }} --ignore-not-found --wait=false' EXIT
    kubectl debug node/{{ node }} -n default -it --image=mirror.gcr.io/alpine:latest --profile=sysadmin

[doc('Delete local Flux Kustomization')]
delete-ks ns ks:
    just kube render-local-ks "{{ ns }}" "{{ ks }}" | kubectl delete -f -

[doc('Prune pods in Failed, Pending, or Succeeded state')]
prune-pods:
    for phase in Failed Pending Succeeded; do
        kubectl delete pods -A --field-selector status.phase="$phase" --ignore-not-found=true
    done

[arg('resource', pattern='hr|ks|gitrepo|ocirepo|es')]
[doc('Sync a resource')]
sync resource:
    kubectl get {{ resource }} --no-headers -A | while read -r ns name _; do
        kubectl -n "$ns" annotate --field-manager flux-client-side-apply --overwrite {{ resource }} "$name" \
            "force-sync=$(date +%s)" \
            "reconcile.fluxcd.io/requestedAt=$(date +%s)" \
            "reconcile.fluxcd.io/forceAt=$(date +%s)"
    done

[doc('Run Sure bank sync once, attached: --dry-run to only report, monzo-login to authorise Monzo')]
sure-bank-sync *args:
    # The job stays for its logs; the cronjob's ttlSecondsAfterFinished removes it after a day.
    job="sure-bank-sync-$(date +%s)"
    extra="$(printf '%s\n' {{ args }} | jq -Rsc 'split("\n") | map(select(length > 0))')"
    kubectl -n default create job "${job}" --from=cronjob/sure-bank-sync --dry-run=client -o json \
        | jq --argjson extra "${extra}" \
            '.spec.template.spec.containers[0] |= (.args += $extra | .stdin = true | .stdinOnce = true | .tty = true)' \
        | kubectl apply -f - >/dev/null
    until pod="$(kubectl -n default get pod -l batch.kubernetes.io/job-name="${job}" -o name)" && [[ -n "${pod}" ]]; do
        sleep 1
    done
    kubectl -n default wait "${pod}" --for=condition=Ready --timeout=5m >/dev/null
    kubectl -n default attach -it -c app "${pod}" || kubectl -n default logs "${pod}"
    echo "Logs: kubectl -n default logs job/${job}"

[arg('env', pattern='t3-hyperion-[0-9]+')]
[doc('Mint a one-time T3 Code pairing code and link')]
t3-pair env='t3-hyperion-0' ttl='1h':
    kubectl -n t3 exec sts/{{ env }} -- t3 auth pairing create --log-level warn --json \
        --ttl "{{ ttl }}" --label "just kube t3-pair" --base-url "https://{{ env }}.hera.ac" \
        | jq -r '"Code:    \(.credential)", "Link:    \(.pairUrl)", "Expires: \(.expiresAt)"'

[doc('View a secret')]
view-secret ns secret:
    kubectl view-secret -n {{ ns }} {{ secret }}

[private]
render-local-ks ns ks:
    flate build ks --namespace "{{ ns }}" --output yaml "{{ ks }}"
