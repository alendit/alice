// One read-only archive per short-lived worker. Never use a member name as
// a filesystem path. Return a byte offset for stored members, 0 for streams.
#include <emscripten/emscripten.h>
#include <stdio.h>
#include "unzip.h"

#define INPUT "/input/archive"
#define BAD (-1)
#define UNSUPPORTED (-2)
#define LIMIT (-3)
#define MAX_ENTRIES 50000

EM_JS(void, member, (int id, const void *name, int bytes, double size), {
    const text = new TextDecoder().decode(HEAPU8.subarray(name,name+bytes));
    Module['addMember'](id,text,size);
});

// The regular PK3 reader already understands ZIP central directories,
// including the sizes and CRC when the local header uses a data descriptor.
static unz_s *zip;
EMSCRIPTEN_KEEPALIVE int listZip(void) {
    zip=unzOpen(INPUT);
    if (!zip || unzGoToFirstFile(zip)) return BAD;
    if (zip->gi.number_entry>MAX_ENTRIES) return LIMIT;
    for (unsigned i=0;i<zip->gi.number_entry;i++) {
        char name[2048];
        unz_file_info info;
        if (unzGetCurrentFileInfo(zip,&info,name,sizeof(name),NULL,0,NULL,0)) return BAD;
        if (info.size_filename<sizeof(name)) member(i,name,info.size_filename,info.uncompressed_size);
        if (i+1<zip->gi.number_entry && unzGoToNextFile(zip)) return BAD;
    }
    return 0;
}
EMSCRIPTEN_KEEPALIVE int openZip(unsigned id) {
    if (id>=zip->gi.number_entry || unzGoToFirstFile(zip)) return BAD;
    for (unsigned i=0;i<id;i++) if (unzGoToNextFile(zip)) return BAD;
    unz_file_info info=zip->cur_file_info;
    if ((info.flag&1) || (info.compression_method!=0 && info.compression_method!=8)) return UNSUPPORTED;
    if (unzOpenCurrentFile(zip)) return BAD;
    if (info.compression_method==8) return 0;
    unsigned offset=zip->pfile_in_zip_read->pos_in_zipfile+zip->byte_before_the_zipfile;
    if (unzCloseCurrentFile(zip) || info.compressed_size!=info.uncompressed_size) return BAD;
    return (int)offset;
}
EMSCRIPTEN_KEEPALIVE int readZip(unsigned char *buf, int n) {
    if (unzReadCurrentFile(zip,buf,n)!=n) return BAD;
    if (!zip->pfile_in_zip_read->rest_read_uncompressed && unzCloseCurrentFile(zip)) return BAD;
    return 0;
}
