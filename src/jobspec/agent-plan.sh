set -u
start=$(date +%s)
"$@"
code=$?
# BusyBox cp does not overwrite /dev/termination-log.
cat /workspace/plan/info.json > /dev/termination-log
echo "{\"plan\":$(( $(date +%s) - start ))}" > /workspace/out/plan.json
exit "$code"
