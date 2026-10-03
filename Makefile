# Convenience entry points. Every target is a thin wrapper over scripts/*.sh.
.PHONY: all setup model build run test smoke package release icon clean distclean

# Override to build for something other than each script's default, e.g.
# `make build ARCH=arm64`. Accepts universal (arm64 + x86_64), host, arm64,
# or x86_64. `make build` and `make package` default to universal; the tests
# default to this Mac's own architecture.
ifneq ($(ARCH),)
export DAYSCRIBE_ARCHS = $(ARCH)
endif

all: build

## Download whisper.cpp and build its static libraries (no model download).
setup:
	./scripts/bootstrap.sh --engine-only

## Download the Whisper small.en model (~488 MB) into models/.
model:
	./scripts/fetch-model.sh

## Download everything needed, then build a universal dist/DayScribe.app.
build:
	./scripts/build.sh

## Build (if needed) and launch the app.
run: build
	open dist/DayScribe.app

## Run the unit tests. Does not need the model.
test:
	./scripts/test.sh

## Transcribe whisper.cpp's bundled sample with the built app.
smoke:
	./scripts/smoke-test.sh

## Build and zip the app for copying to another Mac.
package:
	./scripts/package.sh

## Build, sign with Developer ID, notarize, and wrap in dist/DayScribe.dmg.
release:
	./scripts/release.sh

## Redraw the app icon into Resources/AppIcon.icns and docs/icon.png.
icon:
	./icon/build-icns.sh

## Remove build products but keep downloads.
clean:
	rm -rf .build dist icon/out

## Remove build products and every downloaded artifact.
distclean: clean
	rm -rf .vendor .tools models
