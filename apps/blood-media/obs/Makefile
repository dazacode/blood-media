# Optional host. No SDK, plugin loader or libobs dependency in the workspace.
OUT ?= ../../../build/obs
TARGET := $(OUT)/blood-media-airplay.plugin
BINARY := $(TARGET)/Contents/MacOS/blood-media-airplay
FLAGS := -mmacosx-version-min=14.0 -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter
LIBS := -framework Foundation -framework AVFoundation -framework CoreVideo -framework CoreMedia \
        -framework CoreAudio -framework CoreGraphics -framework AppKit -framework QuartzCore

.PHONY: all test render-test host-test program-test
all: $(BINARY)

# libobs and its frontend are provided by the OBS host at bundle load time.
$(BINARY): AirPlay.m Output.h Samples.m Samples.h Info.plist
	mkdir -p "$(TARGET)/Contents/MacOS"
	cp Info.plist "$(TARGET)/Contents/"
	xcrun clang $(FLAGS) $(OBS_CPPFLAGS) -O2 -bundle -fvisibility=hidden \
	    -Wl,-undefined,dynamic_lookup AirPlay.m Samples.m $(LIBS) -o "$@"
	codesign --force --sign - "$(TARGET)"

test: $(OUT)/samples-test
	"$(OUT)/samples-test"

$(OUT)/samples-test: Samples.m Samples.h SamplesTest.m
	mkdir -p "$(OUT)"
	xcrun clang $(FLAGS) Samples.m SamplesTest.m $(LIBS) -o "$@"

# Wall-clock pacing requires a real macOS rendering environment.
render-test: $(OUT)/render-test
	"$<"

$(OUT)/render-test: Samples.m Samples.h RenderTest.m
	mkdir -p "$(OUT)"
	xcrun clang $(FLAGS) -O2 Samples.m RenderTest.m $(LIBS) -o "$@"

# Validate the actual module entry points in the official macOS libobs
# runtime. Only uses a generated blank program and an unselected output.
OBS_FRAMEWORKS ?= /Applications/OBS.app/Contents/Frameworks
host-test: all test PluginTest.m
	xcrun clang $(FLAGS) $(OBS_CPPFLAGS) -F"$(OBS_FRAMEWORKS)" -Wl,-rpath,"$(OBS_FRAMEWORKS)" \
	    -framework libobs -framework Foundation -Wl,-needed_library,"$(OBS_FRAMEWORKS)/obs-frontend-api.dylib" \
	    PluginTest.m -o "$(OUT)/load-test"
	"$(OUT)/load-test" "$(abspath $(BINARY))" "$(abspath $(OUT))" "$(OBS_FRAMEWORKS)/libobs-metal.dylib"

# Real raw callbacks with generated program video and silence. No frontend,
# source plugins, sound device, display selection or wireless playback.
program-test: ProgramTest.m AirPlay.m Output.h Samples.m Samples.h
	mkdir -p "$(OUT)"
	xcrun clang $(FLAGS) $(OBS_CPPFLAGS) -O2 -F"$(OBS_FRAMEWORKS)" -Wl,-rpath,"$(OBS_FRAMEWORKS)" \
	    -framework libobs -Wl,-needed_library,"$(OBS_FRAMEWORKS)/obs-frontend-api.dylib" \
	    ProgramTest.m AirPlay.m Samples.m $(LIBS) -o "$(OUT)/program-test"
	@set -e; for format in nv12 p010 i010; do \
	    "$(OUT)/program-test" "$(OBS_FRAMEWORKS)/libobs-metal.dylib" "$(abspath $(OUT))" "$$format"; \
	done
