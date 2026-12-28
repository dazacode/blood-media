# No capture devices, network routes or external test media.
ROOT := ../../..
OUT ?= $(ROOT)/build/studio-tests
CLI ?= $(ROOT)/build/blood-media
NATIVE := ../native
FRAMEWORKS := VideoToolbox Vision CoreImage Metal MetalPerformanceShaders Foundation \
              CoreVideo CoreMedia CoreFoundation CoreGraphics IOSurface
FLAGS := -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter

.PHONY: test camera hardware
test: $(OUT)/studio-tests
	$< "$(abspath $(CLI))"

camera: $(OUT)/camera-tests
	$<

hardware: camera $(OUT)/studio-tests
	$(OUT)/studio-tests "$(abspath $(CLI))" --hardware

$(OUT)/studio-tests: StudioTest.swift
	mkdir -p "$(OUT)"
	xcrun swiftc -O -warnings-as-errors "$<" -o "$@"

$(OUT)/camera-tests: CameraTest.m $(NATIVE)/studio.m $(NATIVE)/Camera.h $(NATIVE)/Luma.h $(NATIVE)/ScaleAndHDR.h $(NATIVE)/Defocus.h
	mkdir -p "$(OUT)"
	xcrun clang $(FLAGS) CameraTest.m $(NATIVE)/studio.m $(addprefix -framework ,$(FRAMEWORKS)) -o "$@"
