# Command Line Tools ships Swift Testing but leaves it off the default search
# path. With full Xcode selected, plain `swift test` works too.
CLT_FRAMEWORKS := /Library/Developer/CommandLineTools/Library/Developer/Frameworks
TEST_FLAGS := -Xswiftc -F$(CLT_FRAMEWORKS) -Xlinker -F$(CLT_FRAMEWORKS) \
	-Xlinker -rpath -Xlinker $(CLT_FRAMEWORKS)
# ponytail: Swift 6.4's build backend intermittently drops the TestingMacros
# plugin flag under CLT; pass it explicitly. Drop once the backend is fixed.
ifeq ($(shell xcode-select -p),/Library/Developer/CommandLineTools)
TEST_FLAGS += -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
endif

.PHONY: build lint test check test-asan build-release

build:
	swift build

lint:
	swift format lint --configuration .swift-format --recursive --parallel --strict Package.swift Sources Tests

test:
	swift test $(TEST_FLAGS)
	python3 Tests/CLITests/test_cli.py

# Sanitizer binary + CLI contract suite: exercises the shipped paths
# (discovery, parsers) where heap errors live. LeakSanitizer is unsupported
# on macOS, hence detect_leaks=0.
test-asan:
	swift build --sanitize=address
	ASAN_OPTIONS=detect_leaks=0 python3 Tests/CLITests/test_cli.py

build-release:
	swift build -c release

check:
	$(MAKE) lint
	$(MAKE) test
