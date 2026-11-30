TARGET = iphone:clang:16.5:14.0
ARCHS = arm64 arm64e

TWEAK_NAME = DYGEARQ
DYGEARQ_FILES = Tweak.m
DYGEARQ_CFLAGS = -fobjc-exceptions -fno-objc-arc -Wno-everything -Wformat -Wformat-signedness -fblocks
DYGEARQ_LDFLAGS = -undefined dynamic_lookup

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/tweak.mk

after-package::
	@mkdir -p packages
	@cp -f $(THEOS_OBJ_DIR)/DYGEARQ.dylib packages/DYGEARQ.dylib 2>/dev/null || true
