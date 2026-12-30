// One read-only archive per short-lived worker. Never use a member name as
// a filesystem path. Return a byte offset for stored members, 0 for streams.
#include <emscripten/emscripten.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "unzip.h"
#include "7z.h"
#include "7zCrc.h"
#include "Lzma2Dec.h"

#define INPUT "/input/archive"
#define BAD (-1)
#define UNSUPPORTED (-2)
#define LIMIT (-3)
#define MAX_ENTRIES 50000
#define CHUNK (256 * 1024)

EM_JS(void, member, (int id, const void *name, int bytes, int wide, double size), {
    const text = new TextDecoder(wide ? 'utf-16le' : 'utf-8').decode(HEAPU8.subarray(name,name+bytes));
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
        if (info.size_filename<sizeof(name)) member(i,name,info.size_filename,0,info.uncompressed_size);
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
EMSCRIPTEN_KEEPALIVE int readZip(Byte *buf, int n) {
    if (unzReadCurrentFile(zip,buf,n)!=n) return BAD;
    if (!zip->pfile_in_zip_read->rest_read_uncompressed && unzCloseCurrentFile(zip)) return BAD;
    return 0;
}

// Use the SDK to validate the 7z index (including compressed headers), but
// don't call SzArEx_Extract: that would allocate the entire solid block.
static FILE *file;
static CSzArEx db;
static Byte input[CHUNK];
static void *allocate(ISzAllocPtr p, size_t n) { return n<=128u*1024*1024 ? malloc(n) : NULL; }
static void release(ISzAllocPtr p, void *b) { free(b); }
static const ISzAlloc alloc={allocate,release};
static SRes readFile(ISeekInStreamPtr p, void *buf, size_t *n) {
    *n=fread(buf,1,*n,file);
    return ferror(file) ? SZ_ERROR_READ : SZ_OK;
}
static SRes seekFile(ISeekInStreamPtr p, Int64 *pos, ESzSeek origin) {
    if (*pos<INT32_MIN || *pos>INT32_MAX || fseek(file,(long)*pos,origin)) return SZ_ERROR_READ;
    *pos=ftell(file);
    return *pos<0 ? SZ_ERROR_READ : SZ_OK;
}
EMSCRIPTEN_KEEPALIVE int list7z(void) {
    file=fopen(INPUT,"rb");
    if (!file) return BAD;
    CrcGenerateTable();
    const ISeekInStream stream={readFile,seekFile};
    CLookToRead2 look;
    LookToRead2_CreateVTable(&look,0);
    look.realStream=&stream; look.buf=input; look.bufSize=sizeof(input);
    LookToRead2_INIT(&look);
    SzArEx_Init(&db);
    int r=SzArEx_Open(&db,&look.vt,&alloc,&alloc);
    if (r==SZ_ERROR_UNSUPPORTED) return UNSUPPORTED;
    if (r==SZ_ERROR_MEM || db.NumFiles>MAX_ENTRIES) return LIMIT;
    if (r) return BAD;
    for (unsigned i=0;i<db.NumFiles;i++) {
        if (SzArEx_IsDir(&db,i)) continue;
        UInt16 name[2048];
        size_t n=SzArEx_GetFileNameUtf16(&db,i,NULL);
        if (n && n<=2048) {
            SzArEx_GetFileNameUtf16(&db,i,name);
            member(i,name,2*(n-1),1,(double)SzArEx_GetFileSize(&db,i));
        }
    }
    return 0;
}

// Reuse the dictionary if the second pack follows the first in the same
// stream. A preceding file in a solid block must be decoded, not retained.
static CLzma2Dec decoder;
static UInt32 folder=UINT32_MAX, selected, crc;
static UInt64 packedLeft, position, end;
static size_t cursor, available;
static int lzma2;
static int decode(Byte *out, size_t n) {
    while (n) {
        if (!available) {
            size_t take=packedLeft>CHUNK ? CHUNK : (size_t)packedLeft;
            if (fread(input,1,take,file)!=take) return BAD;
            cursor=0; available=take; packedLeft-=take;
        }
        size_t src=available,dest=n;
        ELzmaStatus status;
        int r=lzma2 ? Lzma2Dec_DecodeToBuf(&decoder,out,&dest,input+cursor,&src,LZMA_FINISH_ANY,&status)
                    : LzmaDec_DecodeToBuf(&decoder.decoder,out,&dest,input+cursor,&src,LZMA_FINISH_ANY,&status);
        if (r || (!src && !dest)) return BAD;
        cursor+=src; available-=src; out+=dest; position+=dest; n-=dest;
    }
    return 0;
}
EMSCRIPTEN_KEEPALIVE int open7z(unsigned id, Byte *scratch) {
    if (id>=db.NumFiles) return BAD;
    UInt32 f=db.FileToFolder[id];
    const CSzAr *ar=&db.db;
    if (f>=ar->NumFolders) return BAD;
    UInt64 start=db.UnpackPositions[id]-db.UnpackPositions[db.FolderToFile[f]];
    if (start>1536u*1024*1024) return LIMIT;
    end=start+SzArEx_GetFileSize(&db,id);
    if (end>SzAr_GetFolderUnpackSize(ar,f)) return BAD;
    if (folder!=f || position>start) {
        const Byte *data=ar->CodersData+ar->FoCodersOffsets[f];
        CSzData sd={data,ar->FoCodersOffsets[f+1]-ar->FoCodersOffsets[f]};
        CSzFolder block;
        if (SzGetNextFolderItem(&block,&sd) || sd.Size) return BAD;
        if (block.NumCoders!=1 || block.NumPackStreams!=1) return UNSUPPORTED;
        const CSzCoderInfo *coder=block.Coders;
        const Byte *props=data+coder->PropsOffset;
        UInt32 pack=ar->FoStartPackStreamIndex[f];
        UInt64 offset=db.dataPos+ar->PackPositions[pack];
        packedLeft=ar->PackPositions[pack+1]-ar->PackPositions[pack];
        if (offset>INT32_MAX) return LIMIT;
        if (!coder->MethodID) return end<=packedLeft && offset+start<=INT32_MAX ? (int)(offset+start) : BAD;
        lzma2=coder->MethodID==0x21;
        if (lzma2 ? coder->PropsSize!=1 : coder->MethodID!=0x30101 || coder->PropsSize!=5) return UNSUPPORTED;
        if (fseek(file,(long)offset,SEEK_SET)) return BAD;
        Lzma2Dec_Free(&decoder,&alloc);
        Lzma2Dec_Construct(&decoder);
        int r=lzma2 ? Lzma2Dec_Allocate(&decoder,*props,&alloc)
                    : LzmaDec_Allocate(&decoder.decoder,props,5,&alloc);
        if (r) return r==SZ_ERROR_MEM ? LIMIT : BAD;
        if (lzma2) Lzma2Dec_Init(&decoder); else LzmaDec_Init(&decoder.decoder);
        folder=f; position=0; available=0;
    }
    while (position<start) {
        size_t n=start-position>CHUNK ? CHUNK : (size_t)(start-position);
        if (decode(scratch,n)) return BAD;
    }
    selected=id; crc=CRC_INIT_VAL;
    return 0;
}
EMSCRIPTEN_KEEPALIVE int read7z(Byte *buf, int n) {
    if (n<=0 || position+n>end || decode(buf,n)) return BAD;
    crc=CrcUpdate(crc,buf,n);
    if (position==end && SzBitWithVals_Check(&db.CRCs,selected) &&
        CRC_GET_DIGEST(crc)!=db.CRCs.Vals[selected]) return BAD;
    return 0;
}
