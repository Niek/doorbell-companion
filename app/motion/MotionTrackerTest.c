// cc -std=c11 -Wall -Wextra MotionTrackerTest.c -lm -o /tmp/motion-test && /tmp/motion-test
#include "MotionTracker.h"
#include <assert.h>
#include <stdio.h>

static void sample(MotionTracker *tracker, int rotation, int x, int w, int h, int light) {
  // Render the same upright scene into padded planes at each decoder rotation.
  enum { stride = 176 };
  uint8_t plane[160][stride] = {0};
  int swap = rotation == 90 || rotation == 270;
  for (int j = 0; j < 120; j++) {
    for (int i = 0; i < 160; i++) {
      int moving = i >= x && i < x + w && j >= 100 - h && j < 100;
      int u = rotation == 90 ? j : rotation == 180 ? 159 - i : rotation == 270 ? 119 - j : i;
      int v = rotation == 90 ? 159 - i : rotation == 180 ? 119 - j : rotation == 270 ? i : j;
      plane[v][u] = light + (moving ? 100 : 0);
    }
  }
  motionSample(tracker, &plane[0][0], stride, swap ? 120 : 160, swap ? 160 : 120,
               rotation, tracker->sampled + 200);
}

static void testAveraging(void) {
  MotionTracker t = {.x = 0.5f, .y = 0.5f, .candidateX = 0.5f, .tracked = 1000};
  // Side-to-side gestures should move the crop much less than the subject.
  for (int i = 0; i < 10; i++) {
    float x = i % 2 ? 0.42f : 0.58f;
    motionFollow(&t, x, 1.f - x, t.tracked + 200);
    t.candidateX = x;
    assert(fabsf(t.x - 0.5f) < 0.02f && fabsf(t.y - 0.5f) < 0.02f);
  }
  // A consistent walk should catch up without waiting for old samples to expire.
  for (int i = 1; i <= 6; i++) {
    float x = 0.42f + 0.05f * i;
    motionFollow(&t, x, 0.5f, t.tracked + 200);
    t.candidateX = x;
  }
  assert(t.x >= 0.72f && t.x <= 0.8f);

  // The average should be consistent across different sampling rates.
  MotionTracker slow = {.x = 0.5f, .y = 0.5f, .candidateX = 0.6f, .tracked = 1000};
  MotionTracker fast = slow;
  motionFollow(&slow, 0.6f, 0.5f, 2000);
  for (int i = 1; i <= 5; i++) motionFollow(&fast, 0.6f, 0.5f, 1000 + i * 200);
  assert(fabsf(fast.x - slow.x) < 0.0001f);
}

static void testPan(int fps) {
  MotionPan pan = {0};
  float dt = 1.f / fps;
  assert(!motionPanStep(&pan, 0, 0, dt));
  // Follow a steady walk with a new observation every 200 ms. The pan should
  // still be moving between observations, including on the next update.
  for (int i = 1; i <= 5; i++) {
    for (int j = 0; j < fps / 5; j++) {
      float previous = pan.x;
      assert(motionPanStep(&pan, 0.05f * i, 0, dt));
      assert(pan.x > previous && pan.x <= 0.05f * i && pan.y == 0);
      if (i > 1) assert(pan.vx > 0.12f);
    }
  }
  assert(fabsf(pan.x - 0.192f) < 0.003f);
  // A delayed display callback or sudden switch must not produce a jump.
  float previous = pan.x;
  assert(motionPanStep(&pan, -0.3f, 0, 1.f));
  assert(fabsf(pan.x - previous) < 0.04f);
  for (int i = 0; i < fps * 3; i++) {
    previous = pan.x;
    motionPanStep(&pan, -0.3f, 0, dt);
    assert(fabsf(pan.x - previous) < 0.5f * dt);
    assert(pan.x >= -0.30001f);
  }
  assert(!motionPanStep(&pan, -0.3f, 0, dt));
  assert(pan.x == -0.3f && pan.vx == 0);
}

int main(void) {
  testAveraging();
  testPan(30);
  testPan(60);
  testPan(90);
  testPan(120);
  for (int rotation = 0; rotation < 360; rotation += 90) {
    MotionTracker t = {0};
    for (int i = 0; i < 12; i++) {
      sample(&t, rotation, 10 * i, 40, 16, 40); // distant traffic
      assert(t.x == 0.5f && t.y == 0.5f);
    }
    for (int i = 0; i < 5; i++) {
      sample(&t, rotation, 0, 0, 0, i % 2 ? 80 : 40); // exposure changes
      assert(t.x == 0.5f && t.y == 0.5f);
    }
    sample(&t, rotation, 0, 0, 0, 40);
    sample(&t, rotation, 8, 24, 72, 40);
    assert(t.x == 0.5f); // one change is insufficient
    sample(&t, rotation, 16, 24, 72, 40);
    assert(t.x < 0.32f);
    float held = t.x;
    for (int i = 0; i < 20; i++) sample(&t, rotation, 16, 24, 72, 40);
    assert(t.x == held);
    sample(&t, rotation, 16, 24, 72, 40);
    assert(t.x > held && t.x < 0.5f);
    for (int i = 0; i < 20; i++) sample(&t, rotation, 16, 24, 72, 40);
    assert(t.x == 0.5f && t.y == 0.5f);
    for (int i = 0; i < 5; i++) sample(&t, rotation, 100 + 8 * i, 24, 72, 40);
    assert(t.x > 0.75f);
    sample(&t, (rotation + 90) % 360, 132, 24, 72, 40);
    assert(t.x == 0.5f && t.y == 0.5f);
    for (int i = 0; i < 4; i++) sample(&t, rotation, 12 * i, 24, 40, 40);
    assert(t.x < 0.3f && t.y > 0.55f && t.y < 0.7f);
    uint8_t blank[160 * 120] = {0};
    motionSample(&t, blank, 160, 160, 120, rotation, t.sampled + 1500); // playback gap
    assert(t.x == 0.5f && t.y == 0.5f);
  }
  puts("Motion tracker tests passed");
}
