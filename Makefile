SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
export V_C_ERROR_BUG_REPORT_DISABLED := 1

# Verified compiler baseline is pinned in .v-version and tools/v-commit.
# If bootstrapping a local compiler archive under .toolchain/v, verify its
# SHA-256 before extraction and remove .toolchain/v/AGENTS.md after unzipping.
V ?= $(or $(wildcard .toolchain/v/v),$(shell command -v v))
VLINT ?= $(shell command -v vlint)
DRIFT ?= $(shell command -v drift)
VERSION := $(shell sed -n "s/^[[:space:]]*version: '\(.*\)'[[:space:]]*$$/\1/p" v.mod)
EPOCH := $(shell git log -1 --format=%ct 2>/dev/null || date +%s)
OUT ?= .build/dist
BIN ?=
MODULE_DIRS := journal pages wal index mvcc
FMT_TARGETS := $(wildcard *.v) $(MODULE_DIRS) examples
VMODULES_PATH := $(shell dirname '$(CURDIR)'):$(HOME)/.vmodules
VMOD_ROOT := $(CURDIR)/.build/vmodules
VMODULES_PATH := $(VMOD_ROOT):$(VMODULES_PATH)
# The Linux native suite gates line coverage independently for each runtime V source.
COVERAGE_FILES := $(filter-out %_test.v,$(wildcard *.v $(addsuffix /*.v,$(MODULE_DIRS))))

.PHONY: vmod-shim test coverage fmt vet lsan tsan lint check-imports check-docs ext-probe restart-check drift-check drift-gate bridge-provenance check package clean

vmod-shim:
	@mkdir -p '$(VMOD_ROOT)'
	@ln -sfn '$(CURDIR)' '$(VMOD_ROOT)/storage'

test: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/test.py

coverage: vmod-shim
	rm -rf -- .build/cover
	mkdir -p .build/cover
	@tests=$$(python3 tools/test.py --list); \
	mapfile -t test_files <<< "$$tests"; \
	VMODULES='$(VMODULES_PATH)' '$(V)' -coverage .build/cover test "$${test_files[@]}"
	'$(V)' cover --json .build/cover/report.json .build/cover
	@expected=(); for file in $(COVERAGE_FILES); do \
		path=$$(realpath -e -- "$$file"); expected+=(--expect "$$path"); \
	done; python3 tools/check_v_coverage.py .build/cover/report.json --fail-under 65 "$${expected[@]}"

fmt:
	'$(V)' fmt -verify $(FMT_TARGETS)

vet: vmod-shim
	@mapfile -t v_files < <(find . -maxdepth 3 -name '*.v' ! -path './.build/*' ! -path './.vendor/*' ! -path './.toolchain/*' ! -path './tools/drift/*' | sed 's|^\./||' | sort); \
	for f in "$${v_files[@]}"; do \
		out=$$(VMODULES='$(VMODULES_PATH)' '$(V)' vet "$$f" 2>&1); \
		if [ -n "$$out" ]; then echo "$$out" >&2; exit 1; fi; \
	done

# Compile and run every module test binary AND public example directly under
# -gc none + ASan/LSan/UBSan to verify 0 leaks without instrumenting vtest.
lsan: vmod-shim
	@mkdir -p .build/lsan
	@mapfile -t test_files < <(find . -maxdepth 2 \( -name '*_test.v' \) ! -path './tools/*' ! -path './.build/*' ! -path './.vendor/*' | sed 's|^\./||' | sort); \
	if [ "$${#test_files[@]}" -eq 0 ]; then echo "no *_test.v files found" >&2; exit 1; fi; \
	for f in "$${test_files[@]}"; do \
		slug="$${f%.v}"; \
		slug="$${slug//\//_}"; \
		out=".build/lsan/$$slug"; \
		echo "[lsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -nocache -skip-running -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$out" "$$f"; \
		ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 \
		UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$out"; \
	done
	@shopt -s nullglob; examples=(examples/*/main.v); \
	if [ "$${#examples[@]}" -eq 0 ]; then echo "no examples/*/main.v files found" >&2; exit 1; fi; \
	for f in "$${examples[@]}"; do \
		dir="$${f%/main.v}"; \
		out=".build/lsan/$${dir//\//_}"; \
		echo "[lsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -nocache -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$out" "$$dir"; \
		ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 \
		UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$out" >/dev/null; \
	done

# Concurrent suites spawning threads (MVCC, WAL group commit, Store transactions).
# Disable ASLR for GCC TSan's shadow memory.
TSAN_TESTS := pages/pages_test.v mvcc/mvcc_test.v mvcc/mvcc_laws_test.v wal/wal_test.v wal/wal_laws_test.v storage_test.v storage_laws_test.v

tsan: vmod-shim
	@mkdir -p .build/tsan
	@for f in $(TSAN_TESTS); do \
		slug="$${f%.v}"; \
		out=".build/tsan/$${slug//\//_}"; \
		echo "[tsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -nocache -skip-running -gc none -cc gcc -cflags '-O0 -fsanitize=thread' -o "$$out" "$$f"; \
		TSAN_OPTIONS=halt_on_error=1 setarch "$$(uname -m)" -R "$$out"; \
	done

# Verify external VMODULES consumer can import storage + all 5 submodules,
# compile cleanly alongside vlib/log (zero shadowing), AND execute cleanly
# under both default GC and -gc none + ASan/LSan/UBSan.
ext-probe: vmod-shim
	@tmp='$(CURDIR)/.build/ext-probe.'$$$$; mkdir "$$tmp"; \
	trap 'rm -rf "$$tmp"' EXIT; \
	printf 'module main\nimport log\nimport storage.wal\nfn main() {\n\t_ = log.Level.info\n\t_ = wal.wal_header_bytes\n}\n' > "$$tmp/shadow_probe.v"; \
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -check "$$tmp/shadow_probe.v"; \
	printf 'module main\nimport base.context as bctx\nimport base.errors\nimport storage\nimport storage.journal\nimport storage.pages\nimport storage.wal\nimport storage.index\nimport storage.mvcc\nfn probe() ! {\n\tassert storage.version == "0.3.1"\n\tvec := [u8(`1`), `2`, `3`, `4`, `5`, `6`, `7`, `8`, `9`]\n\tdefer { unsafe { vec.free() } }\n\tassert pages.crc32c(vec) == u32(0xe3069283)\n\tmut j := journal.open_memory(journal.JournalConfig{\n\t\tdurability:       .memory_only\n\t\tchecksum:         .crc32c\n\t\trecovery:         .strict_fail\n\t\tmax_record_bytes: 1024\n\t\tmax_total_bytes:  65536\n\t})!\n\tdefer { j.destroy() }\n\tev := [u8(`e`), `v`, `1`]\n\tdefer { unsafe { ev.free() } }\n\tmeta := j.append(ev)!\n\tassert meta.seq == 1\n\tmut pg := pages.open_memory(pages.PagerConfig{\n\t\tpage_size:    512\n\t\tmax_pages:    16\n\t\tdurability:   .memory_only\n\t\tchecksum:     .crc32c\n\t\tzero_on_free: true\n\t})!\n\tdefer { pg.destroy() }\n\tmut w := wal.open_memory(wal.WalConfig{\n\t\tdurability:       .memory_only\n\t\tchecksum:         .crc32c\n\t\trecovery:         .strict_fail\n\t\tmax_record_bytes: 2048\n\t\tmax_wal_bytes:    65536\n\t})!\n\tdefer { w.destroy() }\n\tmut bt := index.create_bplus_tree(mut pg, index.BPlusTreeConfig{\n\t\tmax_key_bytes:   64\n\t\tmax_value_bytes: 128\n\t\tmax_entries:     64\n\t})!\n\tdefer { bt.destroy() }\n\tmut ms := mvcc.new_mvcc_store(mvcc.MvccConfig{\n\t\tmax_keys:             32\n\t\tmax_versions_per_key: 8\n\t\tmax_active_snapshots: 8\n\t\tmax_active_txs:       8\n\t\tconflict_policy:      .first_committer_wins\n\t})!\n\tdefer { ms.destroy() }\n\tmut st := storage.open_memory(storage.StoreConfig{\n\t\tpage_size:             512\n\t\tmax_pages:             32\n\t\tmax_wal_record_bytes:  2048\n\t\tmax_wal_bytes:         65536\n\t\tmax_keys:              64\n\t\tmax_versions_per_key:  8\n\t\tmax_active_snapshots:  8\n\t\tmax_active_txs:        8\n\t\tmax_savepoints_per_tx: 4\n\t\tmax_key_bytes:         64\n\t\tmax_value_bytes:       128\n\t\tmax_scan_rows:         64\n\t\tdurability:            .memory_only\n\t\tchecksum:              .crc32c\n\t\trecovery:              .strict_fail\n\t\tconflict_policy:       .first_committer_wins\n\t\tzero_on_free:          true\n\t})!\n\tdefer { st.destroy() }\n\tctx := bctx.background()\n\tmut tx := st.begin(&ctx, storage.TxOptions{\n\t\taccess:     .read_write\n\t\tisolation:  .snapshot_isolation\n\t\tdurability: .memory_only\n\t})!\n\tdefer { tx.destroy() }\n\tk := [u8(`k`)]\n\tdefer { unsafe { k.free() } }\n\tv := [u8(`v`)]\n\tdefer { unsafe { v.free() } }\n\ttx.put(k, v)!\n\ttx.commit()!\n}\nfn main() {\n\tprobe() or {\n\t\terrors.destroy_error(err)\n\t\texit(1)\n\t}\n}\n' > "$$tmp/ext_probe.v"; \
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -o "$$tmp/ext_gc" "$$tmp/ext_probe.v"; \
	"$$tmp/ext_gc"; \
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -nocache -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$tmp/ext_lsan" "$$tmp/ext_probe.v"; \
	ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$tmp/ext_lsan"

lint:
	@test -n '$(VLINT)' || { echo 'vlint not found in PATH' >&2; exit 2; }
	'$(VLINT)' check-config --config vlint.toml .
	'$(VLINT)' --config vlint.toml --fail-on-warn --check-suppressions .

check-imports:
	python3 tools/check_imports.py

check-docs: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/check_docs.py --check-snippets

restart-check: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/restart_check/driver.py

drift-check:
	@test -n '$(DRIFT)' || { echo 'drift not found in PATH' >&2; exit 2; }
	'$(DRIFT)' check .drift

drift-gate: bridge-provenance vmod-shim
	@test -n '$(DRIFT)' || { echo 'drift not found in PATH' >&2; exit 2; }
	@rm -rf .build/events .build/mut-events .build/resolved
	@mkdir -p .build/resolved .build/events .build/mut-events
	'$(DRIFT)' show .drift/contracts --as json --out .build/resolved >/dev/null
	'$(DRIFT)' mutants .drift/contracts --out .build/mutants.json >/dev/null
	VJOBS=1 VMODULES='$(VMODULES_PATH):$(CURDIR)/tools/drift/bridges' DRIFT_CLI='$(DRIFT)' \
		DRIFT_RESOLVED=.build/resolved DRIFT_EVENTS=.build/events \
		DRIFT_MUTANTS=.build/mutants.json DRIFT_MUTATION_EVENTS=.build/mut-events \
		'$(V)' -W -gc none test tools/drift/tests
	'$(DRIFT)' gate .drift/contracts --events .build/events \
		--mutants .build/mutants.json --mutation-events .build/mut-events --explain

bridge-provenance:
	sha256sum -c --quiet tools/drift/bridges/drift_v/PROVENANCE.sha256

check: check-imports check-docs ext-probe fmt vet test lsan tsan lint drift-check drift-gate bridge-provenance

package:
	tools/package.sh storage '$(VERSION)' '$(EPOCH)' '$(OUT)' $(if $(BIN),'$(BIN)')

clean:
	rm -rf .build dist
