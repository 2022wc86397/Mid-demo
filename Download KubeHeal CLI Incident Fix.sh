#!/usr/bin/env bash
set -Eeuo pipefail
APP="$HOME/kubeheal-app"
[ -f "$APP/app.py" ] || { echo "Missing $APP/app.py. Run on the machine where KubeHeal was installed."; exit 1; }
cp "$APP/app.py" "$APP/app.py.backup.$(date +%Y%m%d%H%M%S)"
python3 - "$APP/app.py" <<'PY'
import pathlib,sys
p=pathlib.Path(sys.argv[1]); s=p.read_text()
if 'def watch_pod_deletions():' in s:
    print('Pod watcher already installed; skipping source patch')
    sys.exit(0)
s=s.replace('from kubernetes import client, config','from kubernetes import client, config, watch',1)
anchor='threading.Thread(target=monitor,daemon=True).start()'
assert s.count(anchor)==1, 'Could not locate monitoring thread; source differs from original'
watcher='''# Watch short-lived pod deletions that polling can miss.
# This records observed pod deletions, including intentional kubectl deletions;
# it does not claim that each deletion is an application crash.
def watch_pod_deletions():
    seen = {}
    while True:
        w = watch.Watch()
        try:
            # Start from a current list version to avoid replaying old deletions.
            rv = core.list_namespaced_pod(NS).metadata.resource_version
            for event in w.stream(core.list_namespaced_pod, namespace=NS,
                                  resource_version=rv, timeout_seconds=45):
                if event.get('type') not in ('MODIFIED', 'DELETED'):
                    continue
                pod = event.get('object')
                if not pod or not pod.metadata or not pod.metadata.deletion_timestamp:
                    continue
                uid = pod.metadata.uid
                now = time.time()
                seen = {k:v for k,v in seen.items() if now-v < 300}
                if uid in seen:
                    continue
                seen[uid] = now
                name = (pod.metadata.labels or {}).get('app')
                if not name:
                    continue
                # Only report deletion of pods belonging to our demo deployments.
                try:
                    deployment = apps.read_namespaced_deployment(name, NS)
                    if not any(ref.kind == 'ReplicaSet' for ref in (pod.metadata.owner_references or [])):
                        continue
                    if (deployment.spec.replicas or 0) == 0:
                        continue
                except Exception:
                    continue
                typ = 'POD_DELETED'
                if active(name, typ) or active(name, 'POD_FAILURE'):
                    continue
                try:
                    before = snapshot(name, 'Deletion Observed')
                    before['deleted_pod'] = pod.metadata.name
                    before['event'] = 'Kubernetes pod deletion observed'
                    iid = make(name, typ, 'MEDIUM',
                               'Observe Kubernetes Deployment controller replacement', before)
                    upd(iid, status='RECOVERING',
                        during_json=json.dumps(snapshot(name, 'During Pod Replacement')))
                    progress(iid, 'Pod deletion observed: ' + pod.metadata.name)
                    threading.Thread(target=verify,
                                     args=(iid, name, time.time()), daemon=True).start()
                except Exception as e:
                    print('pod event incident error:', e, flush=True)
        except Exception as e:
            print('pod watch reconnect:', e, flush=True)
            time.sleep(3)
        finally:
            w.stop()

'''
s=s.replace(anchor,anchor+'\n'+watcher+'threading.Thread(target=watch_pod_deletions,daemon=True).start()',1)
p.write_text(s)
PY
python3 -m py_compile "$APP/app.py"
cd "$APP"
TAG="kubeheal:cli-events-$(date +%Y%m%d%H%M%S)"
minikube image build -t "$TAG" .
kubectl -n kubeheal-system set image deployment/kubeheal "kubeheal=$TAG"
kubectl -n kubeheal-system rollout status deployment/kubeheal --timeout=180s
printf '\nUpdated KubeHeal without deleting its incident database.\n'
printf 'Test: kubectl get pods -n kubeheal-demo -l app=backend\n'
printf 'Then: kubectl delete pod POD_NAME -n kubeheal-demo\n'
printf 'Logs: kubectl logs -n kubeheal-system deployment/kubeheal --tail=100\n'
