# No capture devices, network routes or external test media.
ROOT := ../../..
OUT ?= $(ROOT)/build/studio-tests
CLI ?= $(ROOT)/build/blood-media
NATIVE := ../native
FRAMEWORKS := VideoToolbox Vision CoreImage Metal MetalPerformanceShaders Foundation \
              CoreVideo CoreMedia CoreFoundation CoreGraphics IOSurface
FLAGS := -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter

.PHONY: test camera hardware bench
test: $(OUT)/studio-tests
	$< "$(abspath $(CLI))"

camera: $(OUT)/camera-tests
	$<

bench: $(OUT)/camera-bench
	$<

hardware: camera $(OUT)/studio-tests
	$(OUT)/studio-tests "$(abspath $(CLI))" --hardware

$(OUT)/studio-tests: StudioTest.swift
	mkdir -p "$(OUT)"
	xcrun swiftc -O -warnings-as-errors "$<" -o "$@"

$(OUT)/camera-tests: CameraTest.m
$(OUT)/camera-bench: CameraBench.m
$(OUT)/camera-tests $(OUT)/camera-bench: $(NATIVE)/studio.m $(NATIVE)/Camera.h $(NATIVE)/Luma.h $(NATIVE)/CameraInput.h $(NATIVE)/ScaleAndHDR.h $(NATIVE)/Defocus.h
	mkdir -p "$(OUT)"
	xcrun clang $(FLAGS) -O2 $(filter %.m,$^) $(addprefix -framework ,$(FRAMEWORKS)) -o "$@"
