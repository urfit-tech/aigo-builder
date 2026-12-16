# aigo-builder

用 Zig 撰寫的容器映像建置工具。可在 Kubernetes 監看 Git 或 OCI 原始碼封存檔，也可在 GitHub Actions 直接建置。兩條路徑都使用 BuildKit，建置成功後以 digest 識別輸出映像。部署應用程式由下游流程負責。

本專案採用獨立的 `builder.aigo.dev/v1alpha1` API、`builder.aigo.dev/` 標籤與註解、`AIGO_*` 設定和 OCI 媒體類型。請使用新的 CRD 與範例。控制器不會接管或轉換其他 API 群組的既有資源。

## 本機建置

使用 Zig 0.17.1（[mise.toml](mise.toml)），不需要 Rust 工具鏈、其他原始碼目錄或第三方 Zig 套件。效能數據、測試環境與限制見[效能比較](PERFORMANCE.md)。

```sh
zig build
zig build run -- --help
zig build run -- crds
zig build test
zig build integration
```

`zig build` 將四支執行檔放入 `zig-out/bin/`。各程式皆提供 `--help` 與 `--version`。本機要測量效能，請先執行 `zig build -Doptimize=ReleaseSafe`，預設的 `zig build` 會產生 Debug 版本。

| 執行檔 | 用途 |
| --- | --- |
| `aigo-builder` | `controller` 執行協調迴圈、`crds` 輸出宣告、`github-app` 設定 App、`registry-token` 簽發限縮範圍的權杖 |
| `aigo-builder-job` | `fetch archive` 下載並解開原始碼、`plan restore` 還原計畫、`build` 呼叫 buildctl 並寫出建置結果 |
| `aigo-builder-agent` | 重用 Dockerfile 或先前計畫、依需要呼叫模型產生 Dockerfile、用 BuildKit 試建及檢查映像 |
| `aigo-builder-actions` | 在同一個 Actions job 內依序執行 `plan`、`build`、`publish`，最後以 digest 複製到目標 registry |

想先在本機試用，可對已有 Dockerfile 的目錄執行下列命令。這條路徑直接採用現有檔案，不呼叫模型或 BuildKit。輸出目錄應置於原始碼外。

```sh
work=$(mktemp -d)
mkdir "$work/repo"
printf 'FROM scratch\n' > "$work/repo/Dockerfile"
zig-out/bin/aigo-builder-agent --context "$work/repo" --out "$work/plan" \
  --provider offline --model unused --buildkit unix:///tmp/unused.sock
cat "$work/plan/info.json"
```

## 建置映像

`scripts/build-images.sh` 以 ReleaseSafe 交叉編譯 Linux musl 執行檔，使用 `-Dstrip=true` 移除除錯符號，再透過 Docker 建立本機映像。腳本不會推送。最後一個參數可選 `amd64` 或 `arm64`，預設為主機架構。

要產生保留除錯符號的 Linux arm64 版本，可執行 `zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe -Dstrip=false --prefix zig-out/linux-arm64-debug`。Linux arm64 版 Job 會在執行時偵測 SHA-256 與 CRC32 硬體支援，缺少指令時自動使用軟體實作。

```sh
scripts/build-images.sh localhost/aigo 0.1.0
scripts/check-images.sh localhost/aigo 0.1.0
```

- `aigo-builder` 包含控制器、CA 憑證、OpenSSL、Git 和 SSH，使用 UID 65532，唯讀根檔案系統需搭配可寫入的 `/tmp`。
- `aigo-builder-job` 包含其餘三支工具、buildctl、Git 和 SSH。建置 Job 使用 UID 1000。
- `aigo-builder-railpack` 內的 Railpack 與 [Chart](deploy/chart/values.yaml) 指定的 frontend 版本需一致。產生計畫時可能需要連網下載 mise 和語言工具。

### 調整映像層壓縮速度

預設沿用 BuildKit 的壓縮設定。經常更換大型二進位檔時，可選用 gzip 等級 `1`，縮短新映像層的匯出時間。文字檔壓縮後可能較大，請一併評估推送與下載時間。可用值為單一數字 `0` 到 `9`，省略設定即可恢復預設。

| 執行方式 | 啟用快速壓縮 |
| --- | --- |
| 本機 Job | `AIGO_IMAGE_GZIP_LEVEL=1 zig-out/bin/aigo-builder-job build build.json` |
| 本機 Agent | 試建時設定 `AIGO_IMAGE_GZIP_LEVEL=1` |
| Kubernetes | 在 Helm values 的 `extraArgs` 清單中加入 `--image-gzip-level=1`。控制器也接受 `AIGO_IMAGE_GZIP_LEVEL`，命令列優先 |
| GitHub Actions | 在建置、審查工作流程或 `actions/plan` 的 `with` 下設定 `image-gzip-level: '1'`。省略或留空會忽略外層的 `AIGO_IMAGE_GZIP_LEVEL`，沿用 BuildKit 預設值。直接執行 `aigo-builder-actions` 時，請在 `plan` 步驟設定 `AIGO_IMAGE_GZIP_LEVEL=1` |

等級會套用至 Agent 試建和 Job 的各次映像匯出。已快取的映像層不會被強制重壓。更換等級可能改變新映像層及映像的 digest，部署時請使用該次建置回報的 digest。原始碼封存檔和已儲存計畫的格式不受影響。詳見[變更輸入的量測結果](PERFORMANCE.md#變更輸入與映像層壓縮)。

## Kubernetes

### 安裝前

1. 準備能執行 Pod user namespaces（`hostUsers: false`）、ValidatingAdmissionPolicy、NetworkPolicy 與動態 PVC 的 Linux 叢集。每個正在建置的 namespace 使用各自的 BuildKit StatefulSet、快取及 TLS 憑證。同一 namespace 的建置彼此信任。BuildKit 在 Pod 的 user namespace 內需要額外的 Linux capabilities。對互不信任的程式碼，請安排隔離節點與沙箱 runtime，並依叢集調整 `buildkitd.blockedCidrs`。
2. 將上述三個映像放在節點可取得的位置。預設 `ghcr.io/urfit-tech/aigo-builder*` 為發行用的預留名稱。請填入自己的 repository、tag 或 digest，並為執行 Job 的 namespace 配好映像拉取權限。
3. 預設 registry 要能驗證 Ed25519 簽章的 Bearer JWT（`iss=aigo-builder`、`aud=zot`）。簽章 Secret 的 `tls.key` 為 PKCS#8 PEM 私鑰，registry 使用對應的公開憑證。可參考 [測試用 registry](deploy/examples/registry.yaml)，該範例需要事先準備 TLS 和簽章 Secret。使用內部 CA 時設定 `registry.caSecretRef`，控制器只會將公開 CA 發布到 `registry-ca`。叢集內的 registry 還需填入 `registry.inCluster` 以允許 egress。
4. 檢查 [values.yaml](deploy/chart/values.yaml) 的權限。預設 `rbac.clusterWide=true` 會授予控制器跨 namespace 的 Secret 與 Job 權限。設為 `false` 後，由管理員在選定的 namespace 以 RoleBinding 綁定 `<release>-aigo-builder-namespace` ClusterRole。

### 預覽與安裝

替換範例主機與 Secret 名稱。以下只渲染 YAML，不連線到叢集。

```sh
helm template builder deploy/chart --namespace builder-system --include-crds \
  --set registry.host=registry.example.test \
  --set registry.tokenSecretRef.namespace=builder-registry \
  --set registry.tokenSecretRef.name=zot-token-signer \
  --set image.repository=registry.example.test/infra/aigo-builder \
  --set jobImage.repository=registry.example.test/infra/aigo-builder-job \
  --set railpackImage.repository=registry.example.test/infra/aigo-builder-railpack
```

確認設定後，以 `helm upgrade --install builder deploy/chart --namespace builder-system --create-namespace` 搭配相同的 `--set` 或 values 檔安裝。首次安裝包含 CRD。升級前請先檢查並套用 [crds.yaml](deploy/chart/crds/crds.yaml)。

### 第一個 Build

在已獲授權且與控制器分開的 namespace 建立下列物件。`Build` 宣告來源和建置方式，`ClusterBuilder` 定義建置器，每次執行都會留下 `BuildRun`。

```yaml
apiVersion: builder.aigo.dev/v1alpha1
kind: Build
metadata:
  name: whoami
  namespace: team-a
spec:
  source:
    type: git
    git:
      url: https://github.com/traefik/whoami
  builderRef: dockerfile
```

```sh
kubectl -n team-a get buildruns.builder.aigo.dev
kubectl -n team-a get builds.builder.aigo.dev whoami -o jsonpath='{.status.latestImage}'
kubectl -n team-a annotate builds.builder.aigo.dev whoami \
  builder.aigo.dev/rebuild="$(date +%s)" --overwrite
```

- 預設提供 `dockerfile` 與 `railpack`。`agent` 需要另外開啟。可在 [builds.yaml](deploy/examples/builds.yaml) 查看跨 namespace 範例，最後兩個會刻意觸發失敗。
- Git 私有來源用同一 namespace 的 `spec.source.git.credentialsRef`。Secret 加上 `builder.aigo.dev/git-credentials: "true"`，類型為 `kubernetes.io/basic-auth` 或 `kubernetes.io/ssh-auth`，SSH 另需 `known_hosts`。使用 GitHub App 時設定 `githubApp.installationId` 並在控制器的 `github-app-installations` ConfigMap 以 installation ID 授權 namespace。
- 使用 `spec.source.type: archive` 時，以 `spec.source.archive.digest` 指向原始碼 OCI artifact。原始碼與已儲存計畫的媒體類型分別為 `application/vnd.aigo.source.v1+tar` 和 `application/vnd.aigo.plan.v1+tar`。其他 registry 的推送憑證使用 `spec.output.pushSecretRef`，Secret 為 `kubernetes.io/dockerconfigjson` 並加上 `builder.aigo.dev/push-credentials: "true"`。
- 控制器依 Lease 選主，支援 watch、輪詢和 webhook。`webhooks.enabled` 預設關閉，啟用後預設接收路徑為 `/hooks/<provider>`，支援 GitHub、GitHub App、GitLab、Gitea、Forgejo、Bitbucket 和 generic。
- `maxConcurrentBuilds.namespace` 和 `maxConcurrentBuilds.cluster` 分別限制每個 namespace 和全叢集的建置名額，預設都是 1。可用 namespace 註解 `builder.aigo.dev/max-concurrent-builds` 覆寫該 namespace 的上限。控制器可同時觀察既有 Job 和處理等待中的 BuildRun，仍逐筆核准名額。`--once` 依序處理所有項目。
- 控制器預設使用掛載的 ServiceAccount。獨立執行時可指定 `AIGO_BUILDER_KUBE_API`、`AIGO_BUILDER_KUBE_CA_FILE` 與 `AIGO_BUILDER_KUBE_TOKEN_FILE`。它不直接讀取個人 kubeconfig。`registry-token` 和 `github-app create` 的輸出含敏感資料，請勿寫入 CI 日誌。

## 模型與 GitHub Actions

`agent.enabled` 預設關閉。啟用時在 Chart 設定 `agent.provider`、`agent.model`、`agent.auth`。支援 API key Secret、Anthropic 或 OpenAI federation、token exchange。請先確認允許將選取的原始碼與建置訊息傳送給模型服務。可用的協定與環境變數見 [providers.zig](src/agent/providers.zig)。每次最多 20 分鐘、40 回合、4 次試建失敗。`--review` 會先試建現有 Dockerfile。

[可重用工作流程](.github/workflows) 和 [呼叫範例](examples/github-actions) 適用於 GitHub.com。使用前請準備以下條件。

- 在可信任的 checkout 與獨立 Linux runner 上執行。需要 Docker、可啟動 privileged BuildKit 的權限、GitHub CLI、yq。兩個可重用工作流程只允許預設分支的 `push`、`schedule` 或 `workflow_dispatch`。只有預設分支可以寫入共用快取。審查流程只輸出檢查結果或替代 Dockerfile 建議，不會建立 PR 或發布映像。
- 範例使用預留的 `urfit-tech/aigo-builder@v0.1.0`。自建發行版需同步更新範例與 [安裝腳本](actions/plan/install.sh) 內的來源和允許清單。腳本會依 Chart 版本下載 `digests.txt`，透過 `gh release verify-asset` 驗證後才擷取執行檔。尚未準備好可驗證的 release 時，請直接執行本機測試。
- `digests.txt` 需要下列兩筆各一次，將 `<digest>` 換成各自多架構索引的 64 位小寫十六進位值。

```text
aigo-builder-job index ghcr.io/urfit-tech/aigo-builder-job@sha256:<digest>
aigo-builder-railpack index ghcr.io/urfit-tech/aigo-builder-railpack@sha256:<digest>
```

## 驗證

| 指令 | 範圍與額外需求 |
| --- | --- |
| `zig build test` | Zig 單元、資源快照與協定測試，需要 OpenSSL、Git 和 SSH |
| `zig build integration` | 四支 CLI、CRD 比對、Git 解析及固定版本取回、控制器到映像結果、Agent、Actions 全流程。使用本機模擬服務及 git upload-pack，需 Bash、Python 3.11 以上、Git、OpenSSL、yq 和常用 Unix 工具 |
| `scripts/check.sh` | 上述測試、格式、Helm、Actions 包裝腳本和 lint。另需 Helm、yq v4、ripgrep、ShellCheck、actionlint、Ruff |
| `tests/packaging.sh` | 不呼叫 Docker，交叉編譯 amd64 和 arm64，檢查六個映像的輸入檔案、版本與架構。需 `file` 與 yq |
| `python3 tests/kubernetes.py /path/to/envtest` | 指定含 kube-apiserver、etcd、kubectl 的目錄。建立暫時的 HTTPS API Server 與 RBAC，測試 Chart、准入、watch、排隊取消、名額釋出、Job、狀態和 Lease，無需現有叢集。無 worker，Pod 和 Job 的執行狀態由測試注入 |
| `python3 tests/registry.py` | 使用本機 Docker 的 `registry:3` 映像，測試暫時 OCI registry 的下載、推送和還原 |
| `python3 tests/buildkit.py` | 另需 Docker Buildx 預設 builder 與 buildctl。實際試建、替換輸入並重建，從暫時 registry 核對兩個 tag、映像層內容、gzip 等級 9 和 1 的標頭、快取命中與計畫還原 |

最後三項先執行 `zig build`。整合測試使用合成憑證和模型回應，不需要真實模型或 GitHub 帳號。GitHub.com 的 [job context](https://docs.github.com/en/actions/reference/workflows-and-actions/contexts#job-context) 提供 `workflow_repository` 與 `workflow_sha`，本機 actionlint 1.7.12 尚未識別這兩個欄位。`scripts/check.sh` 只對可重用工作流程略過這兩個欄位的未定義診斷。

授權與原始版本資訊見 [LICENSE](LICENSE) 和 [NOTICE](NOTICE)。
