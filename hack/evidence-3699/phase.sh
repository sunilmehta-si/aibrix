#!/usr/bin/env bash
# Runs one evidence phase for #3699: start the vLLM Deployment at 2 replicas,
# apply samples/autoscaling/apa.yaml with the given targetMetric, and record
# what the controller does for up to 8 minutes.
# Usage: phase.sh NAME TARGET_METRIC
set -uo pipefail
name=$1
metric=$2
out=${OUT:-/tmp/evidence}/$name
mkdir -p "$out"
dep=deepseek-r1-distill-llama-8b
pa=deepseek-r1-distill-llama-8b-apa
ctrl="-n aibrix-system deploy/aibrix-controller-manager"

kubectl delete podautoscaler "$pa" --ignore-not-found --wait
kubectl scale deploy/"$dep" --replicas=2
kubectl rollout status deploy/"$dep" --timeout=20m
kubectl -n aibrix-system get deploy aibrix-controller-manager \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}' > "$out/controller-image.txt"
kubectl get pods -l model.aibrix.ai/name="$dep" -o wide > "$out/pods-before.txt"

# What the engine exports for KV cache usage.
pod=$(kubectl get pods -l model.aibrix.ai/name="$dep" -o jsonpath='{.items[0].metadata.name}')
kubectl exec "$pod" -- python3 -c \
  "import urllib.request; print(urllib.request.urlopen('http://localhost:8000/metrics').read().decode())" \
  | grep -E 'cache_usage_perc' > "$out/engine-metrics.txt" || true
kubectl exec "$pod" -- vllm --version > "$out/vllm-version.txt" 2>&1 || true

since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
sed "s/targetMetric: kv_cache_usage_perc/targetMetric: $metric/" samples/autoscaling/apa.yaml > "$out/apa.yaml"
kubectl apply -f "$out/apa.yaml"

for _ in $(seq 1 96); do
  r=$(kubectl get deploy/"$dep" -o jsonpath='{.spec.replicas}')
  echo "$(date -u +%H:%M:%S) spec.replicas=$r" >> "$out/replicas.txt"
  [ "$r" = 1 ] && break
  sleep 5
done
sleep 20

kubectl logs $ctrl --since-time="$since" > "$out/controller.log" 2>&1
grep -E "$metric|Scaling recommendation computed|Successfully rescaled|Scaled resource|Metrics aggregated|Processing metrics snapshot" \
  "$out/controller.log" | grep -F -e "$pa" -e "$metric" -e "$dep" > "$out/controller-excerpt.log" || true
kubectl get podautoscaler "$pa" -o yaml > "$out/podautoscaler.yaml"
kubectl describe podautoscaler "$pa" > "$out/podautoscaler-describe.txt"
kubectl get deploy "$dep" > "$out/deployment.txt"

{
  echo "### $name: targetMetric $metric"
  echo
  echo "controller image: $(cat "$out/controller-image.txt")"
  echo
  echo "engine exports: $(cat "$out/vllm-version.txt" | tail -1)"
  echo '```'
  cat "$out/engine-metrics.txt"
  echo '```'
  echo "replicas: $(head -1 "$out/replicas.txt") -> $(tail -1 "$out/replicas.txt")"
  echo
  echo "controller log excerpt (first 12 matching lines):"
  echo '```'
  head -12 "$out/controller-excerpt.log"
  echo '```'
} >> "${GITHUB_STEP_SUMMARY:-/dev/stdout}"
