LOCAL_PATH := $(call my-dir)
include $(CLEAR_VARS)
LOCAL_MODULE := motion
LOCAL_SRC_FILES := motion.c
LOCAL_LDLIBS := -lm
LOCAL_C_INCLUDES := $(LOCAL_PATH)/../../../../../motion
include $(BUILD_SHARED_LIBRARY)
