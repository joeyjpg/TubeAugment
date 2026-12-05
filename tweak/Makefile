TARGET := iphone:clang:latest:5.0
ARCHS := armv7 arm64
INSTALL_TARGET_PROCESSES = YouTube

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = TubeAugment
TubeAugment_FILES = Tweak.x
TubeAugment_CFLAGS = -Wno-deprecated-declarations
TubeAugment_FRAMEWORKS = Foundation UIKit

include $(THEOS_MAKE_PATH)/tweak.mk
