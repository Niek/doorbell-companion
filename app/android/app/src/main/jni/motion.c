#include <jni.h>
#include "MotionTracker.h"

JNIEXPORT jboolean JNICALL
Java_nl_niek_doorbellcompanion_MotionSink_step(JNIEnv *env, jobject self, jfloatArray state,
                                              jfloat x, jfloat y, jfloat seconds) {
  jfloat values[4];
  (*env)->GetFloatArrayRegion(env, state, 0, 4, values);
  MotionPan pan = {values[0], values[1], values[2], values[3]};
  bool moving = motionPanStep(&pan, x, y, seconds);
  (*env)->SetFloatArrayRegion(env, state, 0, 4, (jfloat[]){pan.x, pan.y, pan.vx, pan.vy});
  return moving;
}

JNIEXPORT jint JNICALL
Java_nl_niek_doorbellcompanion_MotionSink_stateSize(JNIEnv *env, jobject self) {
  return sizeof(MotionTracker);
}

JNIEXPORT void JNICALL
Java_nl_niek_doorbellcompanion_MotionSink_sample(JNIEnv *env, jobject self, jobject state,
                                                jobject plane, jint stride, jint width,
                                                jint height, jint rotation, jlong ms,
                                                jfloatArray focus) {
  MotionTracker *tracker = (*env)->GetDirectBufferAddress(env, state);
  const uint8_t *y = (*env)->GetDirectBufferAddress(env, plane);
  if (!y || width <= 0 || height <= 0 || stride < width ||
      (*env)->GetDirectBufferCapacity(env, plane) < (jlong)(height - 1) * stride + width) return;
  motionSample(tracker, y, stride, width, height, rotation, ms);
  (*env)->SetFloatArrayRegion(env, focus, 0, 2, (jfloat[]){tracker->x, tracker->y});
}
