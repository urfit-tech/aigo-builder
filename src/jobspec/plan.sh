set -eu
start=$(date +%s)
"$@"
echo "{\"plan\":$(( $(date +%s) - start ))}" > /workspace/out/plan.json
