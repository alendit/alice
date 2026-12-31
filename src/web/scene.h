#pragma once
#ifdef __cplusplus
extern "C" {
#endif
int WebUltra(int value);
void WebPresent(int gameplay);
void WebFlush(void);
unsigned WebLightCells(unsigned *table);
unsigned WebLightCell(const float *p);
void WebSource(unsigned texture,int w,int h,const unsigned char *pixels);
#ifdef __cplusplus
}
#endif
