TARGET := iphone:clang:latest:5.0
ARCHS := armv7 arm64
INSTALL_TARGET_PROCESSES = Preferences

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = TubeAugmentPrefs
TubeAugmentPrefs_FILES = RootListController.m
TubeAugmentPrefs_FRAMEWORKS = UIKit
TubeAugmentPrefs_PRIVATE_FRAMEWORKS = Preferences
TubeAugmentPrefs_INSTALL_PATH = /Library/PreferenceBundles
TubeAugmentPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk
