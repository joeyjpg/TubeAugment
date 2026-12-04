TARGET := iphone:clang:latest:5.0
ARCHS := armv7 arm64
INSTALL_TARGET_PROCESSES = Preferences

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = TubeReplacerPlusPrefs
TubeReplacerPlusPrefs_FILES = RootListController.m
TubeReplacerPlusPrefs_FRAMEWORKS = UIKit
TubeReplacerPlusPrefs_PRIVATE_FRAMEWORKS = Preferences
TubeReplacerPlusPrefs_INSTALL_PATH = /Library/PreferenceBundles
TubeReplacerPlusPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk
