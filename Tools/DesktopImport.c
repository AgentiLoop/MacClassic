/* Desktop Import: 68000/System 7 background application. No host filesystem writes.
 * Trap declarations checked against Multiversal Interfaces (autc04/multiversal)
 * and Apple's Universal Interfaces 3.4.1 SCSI.h. Build with build_desktop_import.py.
 * All mutable storage is on the stack; code is PC-relative and has no A5 globals.
 */
typedef unsigned char U8;
typedef unsigned short U16;
typedef unsigned long U32;
typedef short Err;

extern int getBus(void), selectDisk(void), sendCommand(void *), readBus(void *);
extern int completeBus(void *, void *), desktop(void *, void *);
extern void waitEvent(void *);

__asm__(
".section .text.start,\"ax\"\n"
".global _start\n_start:\n bsr.w importer\n .word 0xA9F4\n"
".text\n"
".global getBus\ngetBus:\n subq.l #2,%sp\n move.w #1,-(%sp)\n .word 0xA815\n move.w (%sp)+,%d0\n ext.l %d0\n rts\n"
".global selectDisk\nselectDisk:\n subq.l #2,%sp\n clr.w -(%sp)\n move.w #2,-(%sp)\n .word 0xA815\n move.w (%sp)+,%d0\n ext.l %d0\n rts\n"
".global sendCommand\nsendCommand:\n move.l 4(%sp),%a0\n subq.l #2,%sp\n move.l %a0,-(%sp)\n move.w #10,-(%sp)\n move.w #3,-(%sp)\n .word 0xA815\n move.w (%sp)+,%d0\n ext.l %d0\n rts\n"
".global readBus\nreadBus:\n move.l 4(%sp),%a0\n subq.l #2,%sp\n move.l %a0,-(%sp)\n move.w #5,-(%sp)\n .word 0xA815\n move.w (%sp)+,%d0\n ext.l %d0\n rts\n"
".global completeBus\ncompleteBus:\n move.l 4(%sp),%a0\n move.l 8(%sp),%a1\n subq.l #2,%sp\n move.l %a0,-(%sp)\n move.l %a1,-(%sp)\n move.l #120,-(%sp)\n move.w #4,-(%sp)\n .word 0xA815\n move.w (%sp)+,%d0\n ext.l %d0\n rts\n"
".global desktop\ndesktop:\n move.l 4(%sp),%a0\n move.l 8(%sp),%a1\n subq.l #2,%sp\n move.w #-32768,-(%sp)\n move.l #0x6465736B,-(%sp)\n move.w #0x0100,-(%sp)\n move.l %a0,-(%sp)\n move.l %a1,-(%sp)\n moveq #0,%d0\n .word 0xA823\n move.w (%sp)+,%d0\n ext.l %d0\n rts\n"
".global waitEvent\nwaitEvent:\n move.l 4(%sp),%a0\n subq.l #2,%sp\n clr.w -(%sp)\n move.l %a0,-(%sp)\n move.l #30,-(%sp)\n clr.l -(%sp)\n .word 0xA860\n addq.l #2,%sp\n rts\n"
);

static void zero(U8 *p, U32 n) { while (n--) *p++ = 0; }
static void copy(U8 *to, const U8 *from, U32 n) { while (n--) *to++ = *from++; }
static U32 longAt(const U8 *p) { return ((U32)p[0]<<24)|((U32)p[1]<<16)|((U32)p[2]<<8)|p[3]; }
static void putLong(U8 *p, U32 v) { p[0]=v>>24; p[1]=v>>16; p[2]=v>>8; p[3]=v; }
static void putWord(U8 *p, U16 v) { p[0]=v>>8; p[1]=v; }

#define PB_TRAP(code) do { register void *a0 __asm__("a0") = pb; register long d0 __asm__("d0"); __asm__ volatile(".word " #code : "=d"(d0), "+a"(a0) : : "d1", "a1", "cc", "memory"); return (Err)d0; } while(0)
static Err fileCall(int call, U8 *pb) {
    switch (call) {
    case 0: PB_TRAP(0xA208); /* HCreate */
    case 1: { /* DirCreate */
        register void *a0 __asm__("a0") = pb;
        register long d0 __asm__("d0") = 6;
        __asm__ volatile(".word 0xA260" : "+d"(d0), "+a"(a0) : : "d1", "a1", "cc", "memory");
        return (Err)d0;
    }
    case 2: PB_TRAP(0xA200); /* HOpen */
    case 3: PB_TRAP(0xA20A); /* HOpenRF */
    case 4: PB_TRAP(0xA003); /* Write */
    case 5: PB_TRAP(0xA001); /* Close */
    case 6: PB_TRAP(0xA013); /* FlushVol */
    case 7: PB_TRAP(0xA20C); /* HGetFInfo */
    case 8: PB_TRAP(0xA20D); /* HSetFInfo */
    }
    return -50;
}

static Err command(U8 *cdb, U8 *buffer, U32 length) {
    U8 tib[20]; U16 status=0, message=0;
    Err e = getBus();
    if (e) return e;
    e = selectDisk();
    if (e) return e;
    e = sendCommand(cdb);
    if (!e && length) {
        zero(tib,20); putWord(tib,1); putLong(tib+2,(U32)buffer); putLong(tib+6,length); putWord(tib+10,7);
        e = readBus(tib);
    }
    Err finish = completeBus(&status,&message);
    return e ? e : finish ? finish : status ? -36 : 0;
}

static Err readChunk(U32 *offset, U8 *buffer, U32 length) {
    U8 cdb[10]; zero(cdb,10); cdb[0]=0xC1; putLong(cdb+2,*offset); putWord(cdb+7,length);
    Err e=command(cdb,buffer,length);
    if (!e) *offset+=length;
    return e;
}

static void setup(U8 *pb, U8 *name, U16 volume, U32 directory) {
    zero(pb,80); putLong(pb+18,(U32)name); putWord(pb+22,volume); putLong(pb+48,directory);
}

static Err importItems(U32 count, U16 volume, U32 directory) {
    U8 record[280], pb[80], name[256], buffer[4096];
    U32 offset=0;
    for (U32 item=0; item<count; ++item) {
        Err e=readChunk(&offset,record,280);
        if (e) return e;
        U32 kind=longAt(record), dataLength=longAt(record+4), resourceLength=longAt(record+8);
        if (record[24]>254 || !record[24] || kind>1) return -50;
        /* A leading colon makes a relative HFS path rooted at the Desktop dirID. */
        name[0]=record[24]+1; name[1]=':'; copy(name+2,record+25,record[24]);
        setup(pb,name,volume,directory);
        e=fileCall(kind ? 1 : 0,pb);
        if (e) return e; /* Includes duplicate-name errors: never overwrite or merge. */
        if (kind) continue;
        for (int fork=0; fork<2; ++fork) {
            U32 remaining=fork ? resourceLength : dataLength;
            if (!remaining) continue;
            setup(pb,name,volume,directory); pb[27]=2;
            e=fileCall(fork ? 3 : 2,pb);
            if (e) return e;
            while (remaining && !e) {
                U32 chunk=remaining>sizeof(buffer) ? sizeof(buffer) : remaining;
                e=readChunk(&offset,buffer,chunk);
                if (e) break;
                putLong(pb+32,(U32)buffer); putLong(pb+36,chunk); putWord(pb+44,0);
                e=fileCall(4,pb);
                if (!e && longAt(pb+40)!=chunk) e=-36;
                remaining-=chunk;
            }
            Err closed=fileCall(5,pb);
            if (e || closed) return e ? e : closed;
        }
        setup(pb,name,volume,directory);
        e=fileCall(7,pb);
        if (e) return e;
        copy(pb+32,record+12,8);
        putLong(pb+48,directory); /* HGetFInfo returns a file ID in ioDirID. */
        e=fileCall(8,pb);
        if (e) return e;
    }
    setup(pb,(void*)0,volume,0);
    return fileCall(6,pb);
}

void importer(void) {
    U8 event[16], header[16], cdb[10];
    U16 volume=0; U32 directory=0;
    if (desktop(&volume,&directory)) return;
    for (;;) {
        waitEvent(event);
        zero(cdb,10); cdb[0]=0xC0;
        if (command(cdb,header,16)) continue;
        if (longAt(header)!=0x4D434450 || longAt(header+4)!=1) return;
        U32 identifier=longAt(header+8), count=longAt(header+12);
        if (!identifier) continue;
        Err e=count>4096 ? -50 : importItems(count,volume,directory);
        zero(cdb,10); cdb[0]=0xC2; putLong(cdb+2,identifier); putWord(cdb+6,e);
        if (command(cdb,(void*)0,0)) return; /* Do not retry a possibly completed copy. */
    }
}
