# Shortcuts that work with or without full Xcode (see scripts/toolchain.sh).
SHELL := /bin/bash
ENV := source scripts/toolchain.sh &&

.PHONY: build test selftest app install clean

build:            ## Debug build
	@$(ENV) swift build

test:             ## Unit tests
	@$(ENV) swift test $$SWEEP_TEST_FLAGS

selftest: build   ## Engine checks against a throwaway directory
	@.build/debug/Sweep --selftest

app:              ## build/Sweep.app
	@./build.sh

install:          ## Install to /Applications and launch
	@./build.sh --install

clean:
	@rm -rf .build build
