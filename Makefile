# SPDX-License-Identifier: Apache-2.0
MINGW_CC     ?= x86_64-w64-mingw32-gcc
MINGW_CFLAGS ?=
MINGW_LDFLAGS ?=
OPT_FLAGS    ?= -O2
OPENVR_CFLAGS ?=
TSAN_WARN    ?= $(if $(findstring clang,$(shell $(CXX) --version 2>/dev/null)),,-Wno-tsan)
WARN_FLAGS    = -Wall -Wextra
STRICT_FLAGS  = -Werror

define RUN_CPP_TEST
	@tmp=$$(mktemp -d) || exit 1; trap 'rm -rf "$$tmp"' EXIT; \
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(1) $(WARN_FLAGS) $(STRICT_FLAGS) \
		-std=c++11 -D_GNU_SOURCE -pthread -Isrc tests/test_et_protocol.cpp -o "$$tmp/test" $(LDFLAGS) && \
	"$$tmp/test"
endef

.PHONY: all test test-cpp test-scripts test-asan test-tsan clean install uninstall

all: et_bridge.exe bsb_launcher.exe vrpathreg.exe driver_BeyondEyetracking.so

et_bridge.exe: src/et_bridge.c src/et_bridge_logic.h src/et_bridge_protocol.h
	$(MINGW_CC) $(MINGW_CFLAGS) $(OPT_FLAGS) $(WARN_FLAGS) -std=c11 -municode -Wl,--no-insert-timestamp -o $@ $< $(MINGW_LDFLAGS) -static-libgcc

bsb_launcher.exe: src/bsb_launcher.c src/win_cmdline.h
	$(MINGW_CC) $(MINGW_CFLAGS) $(OPT_FLAGS) $(WARN_FLAGS) -std=c11 -mwindows -municode -Wl,--no-insert-timestamp -o $@ $< $(MINGW_LDFLAGS) -static-libgcc

vrpathreg.exe: src/vrpathreg_stub.c
	$(MINGW_CC) $(MINGW_CFLAGS) $(OPT_FLAGS) $(WARN_FLAGS) -std=c11 -Wl,--no-insert-timestamp -o $@ $< $(MINGW_LDFLAGS) -static-libgcc

driver_BeyondEyetracking.so: src/et_driver.cpp src/et_driver_logic.h src/et_bridge_protocol.h
	$(CXX) $(CPPFLAGS) $(CXXFLAGS) $(OPT_FLAGS) $(WARN_FLAGS) $(OPENVR_CFLAGS) -std=c++11 -D_GNU_SOURCE -fno-exceptions -fno-rtti -fno-math-errno -shared -fPIC -fvisibility=hidden -Wl,--as-needed -Wl,-z,defs -MD -MP -MF driver_BeyondEyetracking.d -o $@ $< $(LDFLAGS)

-include driver_BeyondEyetracking.d

test: test-cpp test-scripts

test-cpp:
	$(call RUN_CPP_TEST,$(OPT_FLAGS))

test-scripts:
	bash tests/test_scripts.sh

test-asan:
	$(call RUN_CPP_TEST,-O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all)

test-tsan:
	$(call RUN_CPP_TEST,-O1 -g -fsanitize=thread $(TSAN_WARN))

install: all
	./scripts/install.sh

uninstall:
	./scripts/uninstall.sh

clean:
	rm -rf dist et_bridge.exe bsb_launcher.exe vrpathreg.exe driver_BeyondEyetracking.so driver_BeyondEyetracking.d
