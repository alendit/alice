#pragma once
// Opt-in local renderer diagnostics. All engine and capture calls are on the
// game thread; the writer only sees a detached reply, never live game state.
#ifdef __cplusplus
extern "C" {
#endif
int AliceControlStart(void);
void AliceControlPoll(void);
void AliceControlEndFrame(void);
int AliceControlActive(void);
void AliceControlFrameMS(double ms);
void AliceControlGPUMS(double ms);
void AliceControlGrid(unsigned width,unsigned height);
// May run on a Metal callback thread long after the raster object is gone.
void AliceControlPresented(double seconds);
enum { ALICE_NO_CAPTURE, ALICE_SHOT, ALICE_PAIR, ALICE_FRESH_PAIR };
int AliceControlCapture(void);
unsigned char *AliceControlPixels(int w,int h,int gridW,int gridH,unsigned sequence,float time);
void AliceControlError(const char *error);
#ifdef __cplusplus
}
#endif
