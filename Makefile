# Snapshot tags are skipped.
VERSION ?= $(shell git describe --tags --always --exclude '*-*' | sed -e 's/^v//')

MY_IMAGE_REPO ?= ghcr.io/$(GITHUB_USER)/karpenter-provider-oxide
IMAGE_REPO ?= ghcr.io/oxidecomputer/karpenter-provider-oxide
HELM_OCI_REPO ?= ghcr.io/oxidecomputer/helm-charts
CONTROLLER_CHART_NAME ?= karpenter-provider-oxide
CRD_CHART_NAME ?= karpenter-provider-oxide-crds
CONTROLLER_CHART_DIR ?= charts/$(CONTROLLER_CHART_NAME)
CRD_CHART_DIR ?= charts/$(CRD_CHART_NAME)
KWOK_CHART_DIR ?= charts/karpenter-provider-oxide-kwok
IMAGE_TAG ?= dev
IMG ?= $(IMAGE_REPO):$(IMAGE_TAG)
KO_DOCKER_REPO ?= $(IMAGE_REPO)
KOCACHE ?= ~/.ko
MAKEFILE_PATH := $(dir $(abspath $(lastword $(MAKEFILE_LIST))))
TOOLS_MOD := $(MAKEFILE_PATH)/tools/go.mod
GO_TOOL := go tool -modfile=$(TOOLS_MOD)
KARPENTER_NAMESPACE ?= kube-system
SHELLCHECK_VERSION ?= v0.11.0

LDFLAGS ?= -ldflags=-X=sigs.k8s.io/karpenter/pkg/operator.Version=$(VERSION)
GOFLAGS += $(LDFLAGS)
WITH_GOFLAGS = GOFLAGS="$(GOFLAGS)"

# go list prints no directory for a module that is not in the module cache yet.
KARPENTER_CORE_DIR = $(shell go mod download sigs.k8s.io/karpenter && go list -m -f '{{ .Dir }}' sigs.k8s.io/karpenter)

GOARCH ?= $(shell go env GOARCH)
BINARY_FILENAME = karpenter-oxide-$(GOARCH)

ifeq (,$(shell go env GOBIN))
GOBIN=$(shell go env GOPATH)/bin
else
GOBIN=$(shell go env GOBIN)
endif

SHELL = /usr/bin/env bash -o pipefail
.SHELLFLAGS = -ec

SHELL_SOURCES = $(shell git ls-files --cached --others --exclude-standard '*.sh')

.PHONY: all
all: precommit


.PHONY: help
help: ## Display this help.
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n"} /^[a-zA-Z_0-9-]+:.*?##/ { printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2 } /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } ' $(MAKEFILE_LIST)

##@ Development

.PHONY: generate
generate: ## Generate deepcopy code and CRDs w/ controller-gen, vendor the karpenter.sh CRDs, and refresh chart docs
	go generate ./...
	$(CONTROLLER_GEN) object crd paths="./pkg/apis/..." \
		output:crd:artifacts:config=pkg/apis/crds
	cp $(KARPENTER_CORE_DIR)/pkg/apis/crds/* pkg/apis/crds
	cp pkg/apis/crds/* $(CRD_CHART_DIR)/templates
	$(call chart-schemas)
	$(HELM_DOCS) --chart-search-root charts

.PHONY: docs
docs: ## Build the single-page documentation preview.
	hack/docs.sh build

.PHONY: docs-serve
docs-serve: ## Serve the single-page documentation preview.
	hack/docs.sh serve

.PHONY: verify
verify: release-check lint-shell lint-charts ## Run linters and vetting on codebase with no commit checks and no mutations.
	"$(GOLANGCI_LINT)" config verify
	$(GOLANGCI_LINT) run
	go vet ./...

.PHONY: lint-shell
lint-shell: shellcheck ## Run shellcheck over the checked-in shell scripts.
	$(SHELLCHECK) --severity=style $(SHELL_SOURCES)

.PHONY: lint-charts
lint-charts: ## Lint the Helm charts and check their values schemas are current.
	$(call chart-schemas,--check)
	$(HELM) lint $(CONTROLLER_CHART_DIR) $(CRD_CHART_DIR) $(KWOK_CHART_DIR)
	$(HELM) template karpenter $(CONTROLLER_CHART_DIR) $(filter-out --create-namespace,$(HELM_OPTS)) \
		--set settings.inventory.enabled=true > /dev/null

.PHONY: fix
fix: golangci-lint ## Perform lint, fmt, and mod/sum file fixes
	go mod tidy
	go fmt ./...
	cd tools/ && go mod tidy
	$(GOLANGCI_LINT) run --fix

.PHONY: test
test: generate ## Run tests.
	go test -v ./... -coverprofile cover.out

.PHONY: coverage
coverage: ## Render the coverage profile written by `make test` as HTML
	go tool cover -html cover.out -o coverage.html

E2E_RUN ?=
GOTESTSUM ?= $(GO_TOOL) gotestsum

.PHONY: e2e
e2e: e2e-clean ## Run the live-cluster e2e suites against the current kube context and Oxide profile. E2E_RUN filters tests.
	mkdir -p $(ARTIFACTS)/e2e
	ARTIFACTS=$(ARTIFACTS) $(GOTESTSUM) --format testdox \
		--junitfile $(ARTIFACTS)/e2e/junit.xml --jsonfile $(ARTIFACTS)/e2e/go-test.json \
		-- -tags e2e -count=1 -timeout 45m $(if $(E2E_RUN),-run '$(E2E_RUN)') ./test/e2e/suites/...

.PHONY: e2e-clean
e2e-clean: ## Delete e2e leftovers from any run, including stale ssh keys
	go run ./test/e2e/sweep

.PHONY: vulncheck
vulncheck: ## Verify code vulnerabilities
	$(GOVULNCHECK) ./pkg/...

.PHONY: licenses
licenses: ## Verifies dependency licenses
	! $(GO_LICENSES) csv ./... | grep -v -e 'MIT' -e 'Apache-2.0' -e 'BSD-3-Clause' -e 'BSD-2-Clause' -e 'ISC' -e 'MPL-2.0'

.PHONY: precommit
precommit: fix verify test release-dry-run ## Run all precommit checks (lint, fix, fmt, tests, release dry run).

.PHONY: update-karpenter
update-karpenter: ## Update kubernetes-sigs/karpenter to latest, then re-vendor its CRDs
	go get -u sigs.k8s.io/karpenter@HEAD
	go mod tidy
	$(MAKE) generate

## Location to install dependencies to
LOCALBIN ?= $(shell pwd)/bin
$(LOCALBIN):
	mkdir -p "$(LOCALBIN)"

export PATH := $(LOCALBIN):$(PATH)

## Tool Binaries
CONTROLLER_GEN ?= $(GO_TOOL) controller-gen
KUBECTL ?= $(LOCALBIN)/kubectl
KO ?= KOCACHE=$(KOCACHE) $(GO_TOOL) ko
GORELEASER ?= $(GO_TOOL) goreleaser
SHELLCHECK ?= $(LOCALBIN)/shellcheck
GOVULNCHECK ?= $(GO_TOOL) govulncheck
GO_LICENSES ?= $(GO_TOOL) go-licenses
GOLANGCI_LINT ?= $(LOCALBIN)/golangci-lint-custom
HELM ?= $(GO_TOOL) helm
HELM_DOCS ?= $(GO_TOOL) helm-docs
HELM_SCHEMA ?= $(GO_TOOL) helm-schema
HELM_SCHEMA_ARGS ?= --append-newline --skip-auto-generation required,default,title

define chart-schemas
	$(HELM_SCHEMA) $(HELM_SCHEMA_ARGS) $(1) --chart-search-root $(CONTROLLER_CHART_DIR) --no-dependencies
	$(HELM_SCHEMA) $(HELM_SCHEMA_ARGS) $(1) --chart-search-root $(CRD_CHART_DIR) --no-dependencies
	$(HELM) dependency build --skip-refresh $(KWOK_CHART_DIR)
	$(HELM_SCHEMA) $(HELM_SCHEMA_ARGS) $(1) --chart-search-root $(KWOK_CHART_DIR) --keep-existing-dep-schemas
endef

.PHONY: tools
tools: kubectl shellcheck $(LOCALBIN) golangci-lint ## Install all required dev tools to the repo's local bin/
	GOBIN="$(LOCALBIN)" go install -modfile=$(TOOLS_MOD) tool

K8S_VERSION ?= $(shell v='$(call gomodver,k8s.io/api)'; \
  [ -n "$$v" ] || { echo "Set K8S_VERSION manually (k8s.io/api replace has no tag)" >&2; exit 1; }; \
  printf '%s\n' "$$v" | sed -E 's/^v?[0-9]+\.([0-9]+).*/1.\1/')

.PHONY: kubectl
kubectl: $(LOCALBIN)
	@command -v $(KUBECTL) >/dev/null 2>&1 && exit 0; \
		v=$$(curl -fsSL "https://dl.k8s.io/release/stable-$(K8S_VERSION).txt"); \
		curl -fsSL -o "$(LOCALBIN)/kubectl" "https://dl.k8s.io/release/$$v/bin/$$(go env GOOS)/$$(go env GOARCH)/kubectl"; \
		chmod +x "$(LOCALBIN)/kubectl"

.PHONY: shellcheck
shellcheck: $(LOCALBIN)
	@command -v $(SHELLCHECK) >/dev/null 2>&1 && exit 0; \
		curl -fsSL "https://github.com/koalaman/shellcheck/releases/download/$(SHELLCHECK_VERSION)/shellcheck-$(SHELLCHECK_VERSION).$$(uname -s | tr '[:upper:]' '[:lower:]').$$(uname -m | sed 's/arm64/aarch64/').tar.gz" \
		| tar -xzf - -C "$(LOCALBIN)" --strip-components=1 "shellcheck-$(SHELLCHECK_VERSION)/shellcheck"

.PHONY: golangci-lint
golangci-lint:
	@echo "Building custom golangci-lint with plugins..."
	go tool -modfile $(TOOLS_MOD) golangci-lint custom --destination $(LOCALBIN) --name golangci-lint-custom

IMAGE_REF_FILE := $(shell echo "$${TMPDIR:-/tmp}")/karpenter-oxide-image-ref

.PHONY: build
build: generate ## Builds a container image using ko and pushes to $KO_DOCKER_REPO
	$(WITH_GOFLAGS) KO_DOCKER_REPO="$(KO_DOCKER_REPO)" $(KO) build --bare ./cmd/controller | tee $(IMAGE_REF_FILE)

.PHONY: build-dev
build-dev: generate ## Builds a container image using ko and pushes to $MY_IMAGE_REPO
	$(WITH_GOFLAGS) KO_DOCKER_REPO="$(MY_IMAGE_REPO)" $(KO) build --bare ./cmd/controller | tee $(IMAGE_REF_FILE)

.PHONY: binary
binary: ## Build the Karpenter controller binary using go build
	go build $(GOFLAGS) -o $(BINARY_FILENAME) ./cmd/controller/...

.PHONY: run
run: ## Run the controller against your local cluster with the latest CRDs. Requires OXIDE_HOST, OXIDE_TOKEN and OXIDE_PROJECT.
	$(KUBECTL) apply -f ./pkg/apis/crds/
		OXIDE_HOST=${OXIDE_HOST} \
		OXIDE_TOKEN=${OXIDE_TOKEN} \
		OXIDE_PROJECT=${OXIDE_PROJECT} \
		SYSTEM_NAMESPACE=$(KARPENTER_NAMESPACE) \
		DISABLE_LEADER_ELECTION=true \
		FEATURE_GATES="NodeOverlay=true,StaticCapacity=true,NodeRepair=true" \
		OXIDE_INVENTORY_ENABLED="true" \
		LOG_LEVEL="debug" \
		go run ./cmd/controller/main.go

ARTIFACTS ?= $(PWD)/_artifacts

.PHONY: manifests
manifests: generate
	rm -rf $(ARTIFACTS)/helm
	mkdir -p $(ARTIFACTS)/helm
	$(HELM) package $(CONTROLLER_CHART_DIR) \
		--version $(VERSION) \
		--app-version $(VERSION) \
		--destination $(ARTIFACTS)/helm
	$(HELM) package $(CRD_CHART_DIR) \
		--version $(VERSION) \
		--app-version $(VERSION) \
		--destination $(ARTIFACTS)/helm
	test -f $(ARTIFACTS)/helm/$(CONTROLLER_CHART_NAME)-$(VERSION).tgz
	test -f $(ARTIFACTS)/helm/$(CRD_CHART_NAME)-$(VERSION).tgz
	$(MAKE) -C kwok bundle VERSION=$(VERSION) ARTIFACTS=$(ARTIFACTS) HELM='$(HELM)'

##@ Dev Deployment

## Extra helm options for the dev deployment targets
CLUSTER_ENDPOINT ?= $(shell $(KUBECTL) config view --minify -o jsonpath='{.clusters[].cluster.server}')
HELM_OPTS ?= --set controller.resources.requests.cpu=1 \
			--set controller.resources.requests.memory=1Gi \
			--set controller.resources.limits.cpu=1 \
			--set controller.resources.limits.memory=1Gi \
			--set settings.featureGates.nodeRepair=true \
			--set settings.featureGates.nodeOverlay=true \
			--set settings.featureGates.staticCapacity=true \
			--set settings.preferencePolicy=Ignore \
			--set logLevel=debug \
			--create-namespace

.PHONY: install-crds
install-crds: generate ## Install CRDs into the K8s cluster specified in ~/.kube/config.
	$(HELM) upgrade --install karpenter-crds $(CRD_CHART_DIR) --take-ownership --force-conflicts

.PHONY: uninstall-crds
uninstall-crds: ## Uninstall CRDs from the K8s cluster specified in ~/.kube/config.
	$(HELM) uninstall karpenter-crds

.PHONY: deploy
deploy: generate ## Deploy the controller to the cluster in ~/.kube/config. Pulls a remote image, but uses the local helm chart.
	$(HELM) upgrade --install karpenter $(CONTROLLER_CHART_DIR) \
		--namespace $(KARPENTER_NAMESPACE) \
		$(HELM_OPTS) \
		--set controller.image.repository=$(IMAGE_REPO) \
		--set controller.image.tag=$(IMAGE_TAG) \
		--wait

.PHONY: helm-apply
helm-apply:
	REF="$$(cat $(IMAGE_REF_FILE))"; \
	$(HELM) upgrade --install karpenter $(CONTROLLER_CHART_DIR) \
		--namespace $(KARPENTER_NAMESPACE) \
		$(HELM_OPTS) \
		--set controller.image.repository="$${REF%:*}" \
		--set controller.image.tag="$${REF##*:}" \
		--set settings.inventory.enabled="true" \
		--set settings.featureGates.nodeOverlay="true" \
		--set settings.featureGates.nodeRepair="true" \
		--set settings.featureGates.staticCapacity="true" \
		--wait

.PHONY: apply
apply: install-crds build-dev helm-apply ## Build/push the image with ko and deploy that exact digest to the current kube context.

.PHONY: undeploy
undeploy: ## Undeploy the controller from the K8s cluster specified in ~/.kube/config.
	$(HELM) uninstall karpenter --namespace $(KARPENTER_NAMESPACE) --wait

define gomodver
$(shell go list -m -f '{{if .Replace}}{{.Replace.Version}}{{else}}{{.Version}}{{end}}' $(1) 2>/dev/null)
endef

##@ CI and Release

.PHONY: ci-verify
ci-verify: generate precommit ## Verify fmt, linters, mod/sum files, generated CRDs, chart docs, etc. and fail if any mutate.
	@git diff --exit-code || { \
		echo; \
		echo "ERROR: working tree is dirty after 'make ci-verify'."; \
		echo "Run 'make fix generate' locally and commit the result."; \
		exit 1; \
	}


.PHONY: release-check
release-check: tools
	$(GORELEASER) check

.PHONY: release-dry-run
release-dry-run: tools ## Build the release artifacts locally without publishing.
	$(GORELEASER) release --snapshot --clean

.PHONY: snapshot-tag
snapshot-tag: ## Tag HEAD as a snapshot prerelease and print the push command (see hack/snapshot-tag.sh). PR= and REMOTE= override detection.
	@hack/snapshot-tag.sh $(if $(PR),--pr $(PR)) $(if $(REMOTE),--remote $(REMOTE))

# GORELEASER_CURRENT_TAG disambiguates a commit carrying both a snapshot and a
# stable tag. The previous tag skips snapshots so changelogs diff against the
# last stable release.
.PHONY: release
release: tools ## Build and push the multi-arch (linux/amd64,linux/arm64) images to ghcr, push the helm charts, and cut a GitHub release.
	set -e; \
	tag="$${GORELEASER_CURRENT_TAG:-}"; \
	[[ -n "$$tag" ]] || tag="$$(git describe --tags --exact-match)"; \
	prev="$$(git describe --tags --abbrev=0 --match 'v[0-9]*.[0-9]*.[0-9]*' --exclude '*-*' "$$tag^" 2>/dev/null || true)"; \
	GORELEASER_CURRENT_TAG="$$tag" GORELEASER_PREVIOUS_TAG="$$prev" $(GORELEASER) release --clean
	for chart in $(ARTIFACTS)/helm/*.tgz; do \
		$(HELM) push "$$chart" "oci://$(HELM_OCI_REPO)" --debug; \
	done
