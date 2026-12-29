# ARCHS and TARGET are conditional so the root Makefile's exported
# values win when built as a subproject.
export ARCHS                ?= arm64 arm64e
export TARGET               ?= iphone:clang:latest:15.0
export THEOS_PACKAGE_SCHEME ?= roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = WBFCVCamUID

WBFCVCamUID_FILES = VCamUIDProbe.m \
                    VCamDanmuProbe.m \
                    ../Shared/VCamPaths.m

WBFCVCamUID_FRAMEWORKS = Foundation UIKit Security
WBFCVCamUID_CFLAGS     = -fobjc-arc -I$(THEOS_PROJECT_DIR)/../Shared
WBFCVCamUID_LDFLAGS    = -undefined dynamic_lookup
WBFCVCamUID_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries

include $(THEOS_MAKE_PATH)/tweak.mk
