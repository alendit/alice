#pragma once
#ifdef __EMSCRIPTEN__
#include <GL/gl.h>
#else
#include <OpenGL/gl.h>
#endif
#ifdef __cplusplus
extern "C" {
#endif
#ifdef __EMSCRIPTEN__
// The browser uses the same stage ABI, never the GL reference path.
enum { aliceNative = 1 };
extern int aliceCompare;
#else
extern int aliceNative, aliceCompare;
#endif
// One scene submission, independent stock and configured views. Outside a
// scene (menus, HUD, cinematics) broadcast the original commands to both.
enum { ALICE_BOTH, ALICE_ORIGINAL_VIEW, ALICE_CONFIGURED_VIEW };
void AliceRasterView(int view);
int AliceOriginalView(void);
void AliceBindOriginal(unsigned name);
int AliceRasterStart(void *layer,int hidden);
void AliceRasterStop(void);
void AliceRasterSize(int width,int height,int drawableWidth,int drawableHeight);
void AliceRasterPresent(void);
int AliceRasterCheckPair(const unsigned char *rgb);
const char *AliceGPUName(void);
int AliceTextureCopy(unsigned name,unsigned level,unsigned width,unsigned height,unsigned cutoff,void *out);
// Reuse the renderer frontend ABI, without creating an OpenGL context.
extern __typeof__(glAlphaFunc) arAlphaFunc;
extern __typeof__(glArrayElement) arArrayElement;
extern __typeof__(glBegin) arBegin;
extern __typeof__(glBindTexture) arBindTexture;
extern __typeof__(glBlendFunc) arBlendFunc;
extern __typeof__(glCallList) arCallList;
extern __typeof__(glClear) arClear;
extern __typeof__(glClearColor) arClearColor;
extern __typeof__(glClearDepth) arClearDepth;
extern __typeof__(glClearStencil) arClearStencil;
extern __typeof__(glClipPlane) arClipPlane;
extern __typeof__(glColor3f) arColor3f;
extern __typeof__(glColor3fv) arColor3fv;
extern __typeof__(glColor4f) arColor4f;
extern __typeof__(glColor4ubv) arColor4ubv;
extern __typeof__(glColorMask) arColorMask;
extern __typeof__(glColorPointer) arColorPointer;
extern __typeof__(glCullFace) arCullFace;
extern __typeof__(glDeleteTextures) arDeleteTextures;
extern __typeof__(glDepthFunc) arDepthFunc;
extern __typeof__(glDepthMask) arDepthMask;
extern __typeof__(glDepthRange) arDepthRange;
extern __typeof__(glDisable) arDisable;
extern __typeof__(glDisableClientState) arDisableClientState;
extern __typeof__(glDrawBuffer) arDrawBuffer;
extern __typeof__(glDrawElements) arDrawElements;
extern __typeof__(glEnable) arEnable;
extern __typeof__(glEnableClientState) arEnableClientState;
extern __typeof__(glEnd) arEnd;
extern __typeof__(glFinish) arFinish;
extern __typeof__(glFogf) arFogf;
extern __typeof__(glFogfv) arFogfv;
extern __typeof__(glGetError) arGetError;
extern __typeof__(glGetIntegerv) arGetIntegerv;
extern __typeof__(glLineStipple) arLineStipple;
extern __typeof__(glLineWidth) arLineWidth;
extern __typeof__(glLoadIdentity) arLoadIdentity;
extern __typeof__(glLoadMatrixf) arLoadMatrixf;
extern __typeof__(glMatrixMode) arMatrixMode;
extern __typeof__(glOrtho) arOrtho;
extern __typeof__(glPixelStorei) arPixelStorei;
extern __typeof__(glPolygonMode) arPolygonMode;
extern __typeof__(glPolygonOffset) arPolygonOffset;
extern __typeof__(glPopMatrix) arPopMatrix;
extern __typeof__(glPushMatrix) arPushMatrix;
extern __typeof__(glReadPixels) arReadPixels;
extern __typeof__(glScissor) arScissor;
extern __typeof__(glShadeModel) arShadeModel;
extern __typeof__(glStencilFunc) arStencilFunc;
extern __typeof__(glStencilMask) arStencilMask;
extern __typeof__(glStencilOp) arStencilOp;
extern __typeof__(glTexCoord2f) arTexCoord2f;
extern __typeof__(glTexCoord2fv) arTexCoord2fv;
extern __typeof__(glTexCoordPointer) arTexCoordPointer;
extern __typeof__(glTexEnvf) arTexEnvf;
extern __typeof__(glTexImage2D) arTexImage2D;
extern __typeof__(glTexParameterf) arTexParameterf;
extern __typeof__(glTexParameterfv) arTexParameterfv;
extern __typeof__(glTranslatef) arTranslatef;
extern __typeof__(glVertex2f) arVertex2f;
extern __typeof__(glVertex2i) arVertex2i;
extern __typeof__(glVertex3f) arVertex3f;
extern __typeof__(glVertex3fv) arVertex3fv;
extern __typeof__(glVertexPointer) arVertexPointer;
extern __typeof__(glViewport) arViewport;
extern __typeof__(glMultiTexCoord2f) arMultiTexCoord2f;
extern __typeof__(glActiveTexture) arActiveTexture;
extern __typeof__(glClientActiveTexture) arClientActiveTexture;
#ifdef __cplusplus
}
#endif
#ifdef __OBJC__
#import <Metal/Metal.h>
id<MTLDevice> AliceDevice();
id<MTLCommandBuffer> AliceCommands();
id<MTLTexture> AliceColor();
id<MTLTexture> AliceDepth();
double AliceGPUTimeMS();
double AliceGPUIntervalMS();
#endif
