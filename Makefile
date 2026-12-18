# Ship's nightly URL moves and upstream publishes no immutable archive URL yet.
# Accept only the source snapshot tested with this SDK.
override SHIP_SHA := a1982691be991ade62f107800eb9bd8c89b6c8fb98b4f1d3ba29b232903f2720
SHIP_URL ?= https://ship-lang.dev/downloads/ship-nightly.tar.gz
export SHIP_SHA SHIP_URL
SHIP_STAMP := .build/ship/.verified-$(SHIP_SHA)
LOCAL_SHIP := .build/local/usr/local/bin/ship
SHIP ?= $(LOCAL_SHIP)
SCHEMA := .build/schema-2026-07-28.json
TASK_SCHEMA := .build/tasks-2026-07-28.json
SDK := $(wildcard libs/mcp_sdk/*.sexp) workspace.sexp
SDK_PROD := $(filter-out %-tests.sexp,$(SDK))
GREETER := .build/greeter
CLIENT := .build/mcp-client
DELAY := .build/delay

.PHONY: all deps check-static test test-build test-ship test-gc-stress test-interop test-conformance
.DELETE_ON_ERROR:

all: $(GREETER) $(CLIENT)

deps: $(SHIP_STAMP)

# Check an explicit local archive on every invocation, even with warm outputs.
.PHONY: verify-archive
ifneq ($(origin SHIP_ARCHIVE),undefined)
$(SHIP_STAMP): verify-archive
endif
$(SHIP_STAMP):
	@scripts/bootstrap.sh ship

$(LOCAL_SHIP): $(SHIP_STAMP)
	$(MAKE) -C .build/ship install-core DESTDIR="$(CURDIR)/.build/local" PREFIX=/usr/local XDG_CACHE_HOME="$(CURDIR)/.build/local/cache"

$(GREETER): $(SDK) $(wildcard apps/greeter/*.sexp) $(SHIP_STAMP) $(SHIP)
	$(SHIP) build --workspace . greeter --program greeter -o "$@"

$(CLIENT): $(SDK) $(wildcard apps/client/*.sexp) $(SHIP_STAMP) $(SHIP)
	$(SHIP) build --workspace . client --program client -o "$@"

$(DELAY): $(SDK) tests/delay/main.sexp $(SHIP_STAMP) $(SHIP)
	$(SHIP) build --workspace . delay --program delay -o "$@"

check-static: $(SHIP_STAMP) $(SHIP)
	$(SHIP) fmt --check-no-provenance workspace.sexp apps libs tests
	for f in scripts/*.sh tests/*.test.sh; do test -f "$$f" && bash -n "$$f" || exit 1; done
	for f in tests/transport/*.test.mjs tests/conformance/run.mjs tests/interop/*.mjs tests/interop/fixtures/*.mjs; do test -f "$$f" && node --check "$$f" || exit 1; done

test: check-static test-build test-ship test-interop test-transport

test-build:
	tests/bootstrap.test.sh
	tests/release.test.sh
	tests/release-gc-floor.test.sh

test-ship: $(SHIP_STAMP) $(SHIP)
	$(SHIP) test --workspace . McpSdk --mode both
	# Ship exposes X509 signing only to native code.
	$(SHIP) test --workspace . SigningTests --mode native
	# Std.Timer checks fiber cancellation through a host call the interpreter denies.
	$(SHIP) test --workspace . TimerTests --mode native

$(SCHEMA):
	@mkdir -p .build
	curl -fsSL --retry 2 https://raw.githubusercontent.com/modelcontextprotocol/modelcontextprotocol/583690ba12fa3fd1c30a316495151226ac37f090/schema/2026-07-28/schema.json -o "$@.tmp"
	@echo "2e3a8972df2154523045cd33e388f8856b3505cbcd7d38d048f3cd3cf6c5d937  $@.tmp" | sha256sum -c -
	@mv "$@.tmp" "$@"

$(TASK_SCHEMA):
	@mkdir -p .build
	curl -fsSL --retry 2 https://raw.githubusercontent.com/modelcontextprotocol/ext-tasks/09781e83a0ff0367b7df591ceb21ad9562d0e229/schema/2026-07-28/schema.json -o "$@.tmp"
	@echo "bf30afb7ac251e3e22c037b7a685f60ef6603031b5484c0d08b1fa0bbe86d460  $@.tmp" | sha256sum -c -
	@mv "$@.tmp" "$@"

tests/interop/node_modules/.installed: tests/interop/package.json tests/interop/package-lock.json
	npm ci --prefix tests/interop --ignore-scripts --no-audit --no-fund
	@touch "$@"

test-interop: $(GREETER) $(CLIENT) $(DELAY) $(SCHEMA) $(TASK_SCHEMA) tests/interop/node_modules/.installed
	SERVER="$(abspath $(GREETER))" CLIENT="$(abspath $(CLIENT))" DELAY="$(abspath $(DELAY))" SCHEMA="$(abspath $(SCHEMA))" TASK_SCHEMA="$(abspath $(TASK_SCHEMA))" npm test --prefix tests/interop

tests/conformance/node_modules/.installed: tests/conformance/package.json tests/conformance/package-lock.json
	npm ci --prefix tests/conformance --ignore-scripts --no-audit --no-fund
	@touch "$@"

test-conformance: $(GREETER) $(CLIENT) tests/conformance/node_modules/.installed
	node tests/conformance/run.mjs

# Optional whole-program builds on Linux. The normal SDK build needs only Ship.
.PHONY: release test-release compact test-compact test-transport test-serial

TRANSPORT_SERVER := .build/transport-server
$(TRANSPORT_SERVER): $(SDK) tests/transport/server/main.sexp $(SHIP_STAMP) $(SHIP)
	@mkdir -p $(@D)
	$(SHIP) build --workspace . transport_server --program transport_server --release -o "$@"

test-serial: test-transport
test-transport: $(TRANSPORT_SERVER) $(GREETER) $(SCHEMA) tests/interop/node_modules/.installed
	SERVER="$(abspath $(TRANSPORT_SERVER))" GREETER="$(abspath $(GREETER))" SCHEMA="$(abspath $(SCHEMA))" node --test tests/transport/serial.test.mjs tests/transport/http.test.mjs tests/transport/multicore.test.mjs

GC_STRESS_DIR := .build/gc-stress
test-gc-stress: $(SHIP_STAMP) $(SHIP) $(TRANSPORT_SERVER) $(GREETER) $(SCHEMA) tests/interop/node_modules/.installed
	@mkdir -p $(GC_STRESS_DIR)
	$(SHIP) test --workspace . McpSdk --mode native --release --quiet -o $(GC_STRESS_DIR)/McpSdk
	$(SHIP) test --workspace . SigningTests --mode native --release --quiet -o $(GC_STRESS_DIR)/SigningTests
	$(SHIP) test --workspace . TimerTests --mode native --release --quiet -o $(GC_STRESS_DIR)/TimerTests
	SHIP_GC=stress $(GC_STRESS_DIR)/McpSdk
	SHIP_GC=stress $(GC_STRESS_DIR)/SigningTests
	SHIP_GC=stress $(GC_STRESS_DIR)/TimerTests
	SHIP_GC=stress SERVER="$(abspath $(TRANSPORT_SERVER))" GREETER="$(abspath $(GREETER))" SCHEMA="$(abspath $(SCHEMA))" node --test tests/transport/serial.test.mjs tests/transport/http.test.mjs tests/transport/multicore.test.mjs

# Build the smaller static profile from an isolated, checksum-pinned musl sysroot.
override MUSL_DEB := musl-dev_1.2.5-3.1~deb13u1_amd64.deb
override MUSL_SHA := a3f7d47e452129bb65aae201d6c115abf4d5d3efb136b38b7c6b4fa03ec065e9
MUSL_URL ?= https://snapshot.debian.org/archive/debian/20260510T204219Z/pool/main/m/musl/$(MUSL_DEB)
export MUSL_SHA MUSL_DEB MUSL_URL
MUSL_STAMP := .build/musl/.verified-$(MUSL_SHA)
ifneq ($(origin MUSL_ARCHIVE),undefined)
$(MUSL_STAMP): verify-archive
endif
$(MUSL_STAMP):
	@scripts/bootstrap.sh musl

RELEASE_DEPS := scripts/release.sh $(SDK_PROD) $(SHIP_STAMP) $(SHIP)
RELEASE_GC_FLOOR_KIB ?= 512
# Only a validated integer can enter the stamp path or a compiler command.
# Treat command-line values as data, including quotes and Make expressions.
override RELEASE_GC_FLOOR_KIB := $(value RELEASE_GC_FLOOR_KIB)
RELEASE_FLOOR := $(shell printf '%s\n' '$(subst ','"'"',$(RELEASE_GC_FLOOR_KIB))' | \
  LC_ALL=C grep -Ex '6[4-9]|[7-9][0-9]|[1-9][0-9]{2,9}')
ifneq ($(RELEASE_FLOOR),$(RELEASE_GC_FLOOR_KIB))
RELEASE_FLOOR :=
endif
RELEASE_CLIENT := .build/release/mcp-client
RELEASE_TRANSPORT := .build/release/transport-server
RELEASE_TARGETS := .build/release/greeter $(RELEASE_CLIENT) $(RELEASE_TRANSPORT)
COMPACT := .build/compact
$(COMPACT)/musl-copyright: $(MUSL_STAMP)
	@mkdir -p $(@D)
	cp .build/musl/usr/share/doc/musl-dev/copyright "$@"

# Keep only the active stamp so switching back to a previous floor rebuilds
# every release binary, even when the last build requested just one target.
ifeq ($(RELEASE_FLOOR),)
.PHONY: invalid-release-floor
$(RELEASE_TARGETS): invalid-release-floor
invalid-release-floor:
	$(error RELEASE_GC_FLOOR_KIB must be an integer >= 64)
else
RELEASE_STAMP := .build/release/.gc-floor-$(RELEASE_FLOOR)
$(RELEASE_TARGETS): $(RELEASE_STAMP)
$(RELEASE_STAMP):
	@mkdir -p $(@D)
	@rm -f $(@D)/.gc-floor-*
	@touch "$@"
endif
$(RELEASE_TARGETS): private RELEASE_ENV := GC_FLOOR_KIB=$(RELEASE_FLOOR)

release: .build/release/greeter $(RELEASE_CLIENT)
compact: $(COMPACT)/greeter $(COMPACT)/mcp-client

$(COMPACT)/greeter $(COMPACT)/mcp-client $(COMPACT)/transport-server: $(COMPACT)/musl-copyright
PROFILE_FOR_TARGET = $(if $(filter $(COMPACT)/%,$@),compact,release)

.build/release/greeter $(COMPACT)/greeter: $(RELEASE_DEPS) $(wildcard apps/greeter/*.sexp)
	$(RELEASE_ENV) scripts/release.sh greeter apps/greeter "$@" $(PROFILE_FOR_TARGET)

$(RELEASE_CLIENT) $(COMPACT)/mcp-client: $(RELEASE_DEPS) $(wildcard apps/client/*.sexp)
	$(RELEASE_ENV) scripts/release.sh client apps/client "$@" $(PROFILE_FOR_TARGET)

$(RELEASE_TRANSPORT) $(COMPACT)/transport-server: $(RELEASE_DEPS) tests/transport/server/main.sexp
	$(RELEASE_ENV) scripts/release.sh transport_server tests/transport/server "$@" $(PROFILE_FOR_TARGET)

test-release: release $(RELEASE_TRANSPORT)
test-release: TRANSPORT_BIN := $(RELEASE_TRANSPORT)
test-compact: compact $(COMPACT)/transport-server
test-compact: TRANSPORT_BIN := $(COMPACT)/transport-server
TEST_BIN = .build/$(patsubst test-%,%,$@)
test-release test-compact: $(DELAY) $(SCHEMA) $(TASK_SCHEMA) tests/interop/node_modules/.installed tests/conformance/node_modules/.installed
	SERVER="$(abspath $(TRANSPORT_BIN))" GREETER="$(abspath $(TEST_BIN)/greeter)" SCHEMA="$(abspath $(SCHEMA))" node --test tests/transport/serial.test.mjs tests/transport/http.test.mjs tests/transport/multicore.test.mjs
	SHIP_GC=stress SERVER="$(abspath $(TRANSPORT_BIN))" GREETER="$(abspath $(TEST_BIN)/greeter)" SCHEMA="$(abspath $(SCHEMA))" node --test tests/transport/serial.test.mjs tests/transport/http.test.mjs
	SERVER="$(abspath $(TEST_BIN)/greeter)" CLIENT="$(abspath $(TEST_BIN)/mcp-client)" DELAY="$(abspath $(DELAY))" SCHEMA="$(abspath $(SCHEMA))" TASK_SCHEMA="$(abspath $(TASK_SCHEMA))" npm test --prefix tests/interop
	SERVER="$(abspath $(TEST_BIN)/greeter)" CLIENT="$(abspath $(TEST_BIN)/mcp-client)" node tests/conformance/run.mjs
