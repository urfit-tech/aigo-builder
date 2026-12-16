set -eu
start=$(date +%s)
mkdir -p /workspace/plan /workspace/out
if [ -f /etc/aigo-builder/git/ssh-privatekey ]; then
  install -m 0600 /etc/aigo-builder/git/ssh-privatekey /tmp/id
  export GIT_SSH_COMMAND="ssh -i /tmp/id -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/aigo-builder/git/known_hosts"
fi
if [ -f /etc/aigo-builder/git/password ]; then
  authority=${1#*://}
  authority=${authority%%/*}
  git config --global "credential.${1%%://*}://${authority##*@}.helper" '!f() { echo username=$(cat /etc/aigo-builder/git/username); echo password=$(cat /etc/aigo-builder/git/password); }; f'
fi
git init -q /workspace/src
git -C /workspace/src remote add origin -- "$1"
git -C /workspace/src fetch -q --depth=1 --no-tags origin "$2"
git -C /workspace/src checkout -q --detach FETCH_HEAD
test "$(git -C /workspace/src rev-parse HEAD)" = "$2"
git -C /workspace/src submodule update -q --init --recursive --depth=1
echo "{\"fetch\":$(( $(date +%s) - start ))}" > /workspace/out/fetch.json
