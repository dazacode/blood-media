# No capture devices, network routes or external test media.
ROOT := ../../..
OUT ?= $(ROOT)/build/studio-tests
CLI ?= $(ROOT)/build/blood-media
NATIVE := ../native
FRAMEWORKS := VideoToolbox Vision CoreImage Metal MetalPerformanceShaders Foundation \
              CoreVideo CoreMedia CoreFoundation CoreGraphics IOSurface CoreML Accelerate
FLAGS := -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter

.PHONY: test camera hardware depth bench
test: $(OUT)/studio-tests
	$< "$(abspath $(CLI))"

camera: $(OUT)/camera-tests
	$<

bench: $(OUT)/camera-bench
	$<

hardware: camera $(OUT)/studio-tests
	$(OUT)/studio-tests "$(abspath $(CLI))" --hardware

# Opt in with a trusted local inverse-depth model. The test never fetches it.
depth: $(OUT)/studio-tests
	@test -n "$(MODEL)" && test -d "$(MODEL)" || { echo 'Set MODEL to a local .mlpackage or .mlmodelc directory'; exit 1; }
	$< "$(abspath $(CLI))" --depth-model "$(abspath $(MODEL))"

$(OUT)/studio-tests: StudioTest.swift
	mkdir -p "$(OUT)"
	xcrun swiftc -O -warnings-as-errors "$<" -o "$@"

$(OUT)/camera-tests: CameraTest.m
$(OUT)/camera-bench: CameraBench.m
$(OUT)/camera-tests $(OUT)/camera-bench: $(NATIVE)/studio.m $(NATIVE)/Camera.h $(NATIVE)/Luma.h $(NATIVE)/CameraInput.h $(NATIVE)/ScaleAndHDR.h $(NATIVE)/Defocus.h $(NATIVE)/Depth.h
	mkdir -p "$(OUT)"
	xcrun clang $(FLAGS) -O2 $(filter %.m,$^) $(addprefix -framework ,$(FRAMEWORKS)) -o "$@"
