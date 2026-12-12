#pragma once

#include <math.h>
#include <stdbool.h>
#include <stdint.h>

// UI-thread state, separate from the detector. Positions are offsets from the
// center in fractions of the scaled frame. Only the cropped axis moves.
typedef struct {
  float x, y, vx, vy;
} MotionPan;

static const float panFrequency = 6.f;

static inline bool motionPanAxis(float *p, float *v, float target, float dt, float decay) {
  float error = *p - target;
  if (fabsf(error) < 0.0001f && fabsf(*v) < 0.001f) {
    *p = target;
    *v = 0;
    return false;
  }
  // Exact critically damped spring step. Limit the pull of a distant target
  // so acquiring a new subject doesn't whip the view across the screen.
  if (error > 0.15f) error = 0.15f;
  if (error < -0.15f) error = -0.15f;
  float slope = *v + panFrequency * error;
  *p += (error + slope * dt) * decay - error;
  *v = (*v - panFrequency * slope * dt) * decay;
  return true;
}

// Advance once per display frame without restarting on each new observation.
static inline bool motionPanStep(MotionPan *pan, float x, float y, float seconds) {
  float dt = seconds > 0.05f ? 0.05f : seconds;
  float decay = expf(-panFrequency * dt);
  bool movingX = motionPanAxis(&pan->x, &pan->vx, x, dt, decay);
  bool movingY = motionPanAxis(&pan->y, &pan->vy, y, dt, decay);
  return movingX || movingY;
}

// Shared by the native WebRTC sinks. Coordinates are fractions of the uncropped,
// upright frame. Only the previous small luma image survives between samples.
enum { MotionWidth = 160, MotionHeight = 120 };
typedef struct {
  uint8_t previous[MotionHeight][MotionWidth];
  int64_t sampled, tracked;
  float x, y, candidateX, candidateY;
  float previousDX, priorDX;
  int rotation;
} MotionTracker;

// With a one-second time constant, roughly 86% of the weight in the average
// comes from the last two seconds of continuous observations.
static inline void motionFollow(MotionTracker *state, float cx, float cy, int64_t ms) {
  float weight = state->tracked ? 1.f - expf(-(float)(ms - state->tracked) / 1000.f) : 1.f;
  float horizontalWeight = weight;
  float deltaX = cx - state->candidateX;

  // A steady walk can outrun the average. After three steps in one direction,
  // favor recent positions and let the crop lead slightly at walking speed.
  if (deltaX * state->previousDX > 0 && deltaX * state->priorDX > 0) {
    float step = (deltaX + state->previousDX + state->priorDX) / 3.f;
    float blend = fminf(1.f, fmaxf(0.f, (fabsf(step) - 0.015f) / 0.03f));
    horizontalWeight += blend * (1.f - weight);
    float lead = fminf(0.08f, fabsf(step) * 1.5f) * blend;
    cx = fminf(1.f, fmaxf(0.f, cx + copysignf(lead, step)));
  }
  if (fabsf(cx - state->x) > 0.02f) state->x += horizontalWeight * (cx - state->x);
  if (fabsf(cy - state->y) > 0.03f) state->y += weight * (cy - state->y);
  state->priorDX = state->previousDX;
  state->previousDX = deltaX;
  state->tracked = ms;
}

static inline void motionSample(MotionTracker *state, const uint8_t *luma, int stride,
                                int width, int height, int rotation, int64_t ms) {
  enum { cols = MotionWidth / 4, rows = MotionHeight / 4 };
  uint8_t tiles[rows][cols] = {0};
  int changed = 0;
  // Map upright sample coordinates to the source, including padded Y planes.
  int dx = 1, dy = stride;
  if (rotation == 90 || rotation == 270) {
    dx = -stride;
    dy = 1;
    luma += (height - 1) * stride;
    int swap = width;
    width = height;
    height = swap;
  }
  if (rotation == 180 || rotation == 270) {
    luma += dx * (width - 1) + dy * (height - 1);
    dx = -dx;
    dy = -dy;
  }
  for (int y = 0; y < MotionHeight; y++) {
    const uint8_t *line = luma + ((2 * y + 1) * height / (2 * MotionHeight)) * dy;
    for (int x = 0; x < MotionWidth; x++) {
      int value = line[((2 * x + 1) * width / (2 * MotionWidth)) * dx];
      int diff = value - state->previous[y][x];
      state->previous[y][x] = value;
      if (diff > 18 || diff < -18) {
        tiles[y / 4][x / 4]++;
        changed++;
      }
    }
  }

  int reset = !state->sampled || state->rotation != rotation || ms - state->sampled > 1000;
  state->rotation = rotation;
  state->sampled = ms;
  if (reset) {
    state->x = state->y = 0.5f;
    state->candidateX = 0;
    state->previousDX = state->priorDX = 0;
    state->tracked = 0;
    return;
  }

  // Group adjacent active tiles. Reject exposure changes, small patches and
  // low, wide motion such as passing traffic. Prefer a nearby, tall subject.
  float best = 0, cx = 0, cy = 0;
  if (changed < MotionWidth * MotionHeight / 3) {
    int queue[rows * cols];
    for (int row = 0; row < rows; row++) {
      for (int col = 0; col < cols; col++) {
        if (tiles[row][col] < 4) continue;
        int left = col, right = col, top = row, bottom = row;
        int count = 1;
        queue[0] = row * cols + col;
        tiles[row][col] = 0;
        for (int i = 0; i < count; i++) {
          int x = queue[i] % cols, y = queue[i] / cols;
          if (x < left) left = x;
          if (x > right) right = x;
          if (y < top) top = y;
          if (y > bottom) bottom = y;
          for (int j = y - 1; j <= y + 1; j++) {
            for (int k = x - 1; k <= x + 1; k++) {
              if (j < 0 || j >= rows || k < 0 || k >= cols || tiles[j][k] < 4) continue;
              queue[count++] = j * cols + k;
              tiles[j][k] = 0;
            }
          }
        }
        int h = bottom - top + 1, w = right - left + 1;
        if (count < 24 || h < 8 || w > 2 * h) continue;
        // Favor the upper body over an outstretched hand near the lens.
        int sum = 0, weight = 0;
        for (int i = 0; i < count; i++) {
          int importance = bottom - queue[i] / cols + 1;
          sum += (queue[i] % cols) * importance;
          weight += importance;
        }
        float x = ((float)sum / weight + 0.5f) / cols;
        float y = (top + 0.4f * h) / rows;
        float score = count * h * (0.5f + y);
        if (state->tracked && fabsf(x - state->x) < 0.15f) score *= 1.5f;
        if (score > best) {
          best = score;
          cx = x;
          cy = y;
        }
      }
    }
  }

  // Require two consistent observations before acquiring or changing subjects.
  // Hold on a visitor who stops moving. Ease home after four quiet seconds.
  if (cx && state->candidateX && fabsf(cx - state->candidateX) < 0.22f &&
      fabsf(cy - state->candidateY) < 0.25f) {
    motionFollow(state, cx, cy, ms);
  } else {
    state->previousDX = state->priorDX = 0;
  }
  if (ms - state->tracked > 4000) {
    state->tracked = 0;
    state->x += (0.5f - state->x) * 0.25f;
    state->y += (0.5f - state->y) * 0.25f;
    if (fabsf(state->x - 0.5f) < 0.005f) state->x = 0.5f;
    if (fabsf(state->y - 0.5f) < 0.005f) state->y = 0.5f;
  }
  state->candidateX = cx;
  state->candidateY = cy;
}
