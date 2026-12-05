TARGET := iphone:clang:latest:5.0
ARCHS := armv7 arm64
INSTALL_TARGET_PROCESSES = YouTube Preferences

include $(THEOS)/makefiles/common.mk

SUBPROJECTS += tweak
SUBPROJECTS += preferences

include $(THEOS_MAKE_PATH)/aggregate.mk
