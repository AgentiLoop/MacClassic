/* Replacement .Sony floppy driver for the Quadra 700 and Macintosh Classic ROMs, in
 * 68000 code that both run: a block device driver that
 * talks to the emulator's FloppyPorts instead of a SWIM chip and drive mechanisms. It
 * serves two drives, numbered 1 and 2 in the drive queue as the real driver numbers the
 * internal and the external drive. Build with Tools/build_floppy_driver.py, which also
 * regenerates Sources/MacClassicCore/FloppyDriverCode.swift.
 *
 * The control and status calls answered, the drive status record and the order of work
 * in Open follow the .Sony replacement in Basilisk II (src/sony.cpp, Christian Bauer),
 * read December 1, 2026; that driver runs in the host, this one in the guest. Driver
 * conventions are from Inside Macintosh: Devices. The code runs from ROM, so it is
 * PC-relative and keeps its only state, a status record for each drive, in the system heap.
 */
typedef unsigned char U8;
typedef unsigned short U16;
typedef unsigned long U32;

/* FloppyPort registers, longs at $50F38000 for drive 1 and $50F38020 for drive 2
 * (see FloppyPort.swift). The Classic's 68000 addresses the same ports as $F38000. */
typedef volatile U32 *Port;
#define PORT(drive) ((Port)(0x50F38000 + ((drive) - 1) * 0x20))
enum { STATUS, BLOCKS, BLOCK, COMMAND, DATA };
enum { READ = 1, WRITE = 2, EJECT = 3, ACCEPT = 4, REWIND = 5, RELEASE = 7 };
enum { PRESENT = 1, LOCKED = 2, ARRIVED = 4 };

/* Drive status record; the drive queue element starts at QLINK. */
enum { WRITEPROT = 2, DISKINPLACE = 3, INSTALLED = 4, SIDES = 5, QLINK = 6, QTYPE = 10,
       TWOSIDEFMT = 18, NEWINTF = 19, MFMDRIVE = 22, MFMDISK = 23, TWOMEGFMT = 24,
       MOUNT = 32, RECORD = 40 };
/* Parameter block and device control entry. */
enum { IOTRAP = 6, IOVREFNUM = 22, CSCODE = 26, CSPARAM = 28, IOBUFFER = 32, IOREQCOUNT = 36, IOACTCOUNT = 40 };
enum { DCTLQHDR = 6, DCTLPOSITION = 16, DCTLSTORAGE = 20, DCTLREFNUM = 24 };
enum { DRIVES = 2 };

extern U32 newPtrSysClear(U32 size);
extern void addDrive(U8 *element, U32 driveAndRefNum);
extern void postEvent(U32 what, U32 message);

__asm__(
".section .text.start,\"ax\"\n"
"header:\n"
" .word 0x6F00\n"                       /* dNeedLock, dNeedTime, read, write, control, status */
" .word 30\n"                           /* accRun every half second */
" .word 0, 0\n"
" .word open-header, prime-header, control-header, status-header, close-header\n"
" .byte 5\n .ascii \".Sony\"\n"
" .align 2\n"
/* A0 = parameter block, A1 = device control entry, also on return. */
"open:\n movem.l %a0-%a1,-(%sp)\n bsr.w driverOpen\n movem.l (%sp)+,%a0-%a1\n rts\n"
"prime:\n movem.l %a0-%a1,-(%sp)\n bsr.w driverPrime\n movem.l (%sp)+,%a0-%a1\n bra.s done\n"
"control:\n movem.l %a0-%a1,-(%sp)\n bsr.w driverControl\n movem.l (%sp)+,%a0-%a1\n"
" cmp.w #1,26(%a0)\n bne.s done\n rts\n"                /* KillIO returns directly */
"status:\n movem.l %a0-%a1,-(%sp)\n bsr.w driverStatus\n movem.l (%sp)+,%a0-%a1\n"
/* Immediate calls return; queued ones finish through jIODone. */
"done:\n move.w 6(%a0),%d1\n btst #9,%d1\n beq.s 1f\n"
" tst.w %d0\n ble.s 2f\n clr.w %d0\n"
"2: move.w %d0,16(%a0)\n rts\n"
"1: tst.w %d0\n ble.s 3f\n clr.w %d0\n rts\n"
"3: move.l 0x8FC,-(%sp)\n rts\n"
"close:\n moveq #-24,%d0\n rts\n"
".text\n"
"newPtrSysClear:\n move.l 4(%sp),%d0\n .word 0xA71E\n move.l %a0,%d0\n rts\n"
"addDrive:\n move.l 4(%sp),%a0\n move.l 8(%sp),%d0\n .word 0xA04E\n rts\n"
"postEvent:\n move.l 4(%sp),%a0\n move.l 8(%sp),%d0\n .word 0xA02F\n rts\n"
);

static int finish(int error) {
    *(volatile short *)0x142 = error; /* DskErr */
    return error;
}

/* The status record of a drive, or null for a drive number that is not ours. */
static U8 *record(U8 *dce, int drive) {
    if (drive < 1 || drive > DRIVES) return 0;
    return *(U8 **)(dce + DCTLSTORAGE) + (drive - 1) * RECORD;
}

/* A disk has arrived: describe it in the status record and leave it to accRun to tell the system. */
static void accept(U8 *s, Port port, U32 status) {
    U32 blocks = port[BLOCKS];
    s[DISKINPLACE] = 1;
    s[WRITEPROT] = status & LOCKED ? 0xFF : 0;
    s[SIDES] = blocks == 800 ? 0 : 0xFF;                     /* 400K is single-sided */
    s[TWOSIDEFMT] = blocks == 800 ? 0 : 0xFF;
    s[MFMDISK] = blocks == 800 || blocks == 1600 ? 0 : 0xFF; /* 400K and 800K are GCR */
    s[TWOMEGFMT] = blocks == 1440 ? 0 : 0xFF;                /* 720K is the other MFM format */
    s[MOUNT] = 1;
    port[COMMAND] = ACCEPT;
}

/* Whether the disk in the drive has boot blocks ('LK'). */
static int startupDisk(Port port) {
    port[BLOCK] = 0;
    port[COMMAND] = READ;
    return port[COMMAND] == 0 && port[DATA] >> 16 == 0x4C4B;
}

int driverOpen(U8 *pb, U8 *dce) {
    U8 *s;
    U32 status;
    int drive;
    *(U32 *)(dce + DCTLPOSITION) = 0;
    /* Driver version 3, as Basilisk II sets: later systems replace anything older. */
    *(U16 *)(dce + DCTLQHDR) = (*(U16 *)(dce + DCTLQHDR) & 0xFF00) | 3;
    finish(0);
    if (*(U32 *)(dce + DCTLSTORAGE)) return 0;
    s = (U8 *)newPtrSysClear(RECORD * DRIVES);
    if (!s) return -108;
    *(U32 *)(dce + DCTLSTORAGE) = (U32)s;
    for (drive = 1; drive <= DRIVES; ++drive, s += RECORD) {
        s[INSTALLED] = 1;
        s[SIDES] = 0xFF;
        s[NEWINTF] = 0xFF;
        s[MFMDRIVE] = 0xFF; /* a SuperDrive */
        status = PORT(drive)[STATUS];
        /* The ROM ejects a disk it cannot start up from, so only a startup disk is in
         * the drive from the beginning. Any other waits for accRun, which first runs
         * when the system is up, and mounts then as a disk put in at that moment. */
        if ((status & PRESENT) && startupDisk(PORT(drive))) accept(s, PORT(drive), status);
        addDrive(s + QLINK, (U32)drive << 16 | *(U16 *)(dce + DCTLREFNUM));
    }
    return 0;
}

int driverPrime(U8 *pb, U8 *dce) {
    int drive = *(short *)(pb + IOVREFNUM);
    U8 *s = record(dce, drive);
    Port port = PORT(drive);
    U32 *buffer = *(U32 **)(pb + IOBUFFER);
    U8 *bytes = (U8 *)buffer;
    int odd = (U32)buffer & 1; /* a 68000 cannot move longs to or from an odd address */
    U32 value;
    U32 count = *(U32 *)(pb + IOREQCOUNT), position = *(U32 *)(dce + DCTLPOSITION);
    U32 block = position >> 9, done, error;
    int writing = pb[IOTRAP + 1] == 3, index;
    *(U32 *)(pb + IOACTCOUNT) = 0;
    if (!s) return finish(-56);
    if (!s[DISKINPLACE]) return finish(-65);
    s[DISKINPLACE] = 2;
    if ((count | position) & 511) return finish(-50);
    if (writing && s[WRITEPROT]) return finish(-44);
    for (done = 0; done < count; done += 512, ++block) {
        if (writing) {
            port[COMMAND] = REWIND;
            if (odd) {
                for (index = 0; index < 128; ++index, bytes += 4)
                    port[DATA] = (U32)bytes[0] << 24 | (U32)bytes[1] << 16 | (U32)bytes[2] << 8 | bytes[3];
            } else {
                for (index = 0; index < 128; ++index) port[DATA] = *buffer++;
            }
            port[BLOCK] = block;
            port[COMMAND] = WRITE;
            if ((error = port[COMMAND]) != 0) return finish((short)error);
        } else {
            port[BLOCK] = block;
            port[COMMAND] = READ;
            if ((error = port[COMMAND]) != 0) return finish((short)error);
            if (odd) {
                for (index = 0; index < 128; ++index, bytes += 4) {
                    value = port[DATA];
                    bytes[0] = value >> 24; bytes[1] = value >> 16; bytes[2] = value >> 8; bytes[3] = value;
                }
            } else {
                for (index = 0; index < 128; ++index) *buffer++ = port[DATA];
            }
        }
    }
    if (!writing) { /* no sector tags: clear TagBuf */
        *(volatile U32 *)0x2FC = 0;
        *(volatile U32 *)0x300 = 0;
        *(volatile U32 *)0x304 = 0;
    }
    *(U32 *)(pb + IOACTCOUNT) = done;
    *(U32 *)(dce + DCTLPOSITION) = position + done;
    return finish(0);
}

int driverControl(U8 *pb, U8 *dce) {
    int drive = *(short *)(pb + IOVREFNUM);
    U8 *s;
    Port port;
    U16 code = *(U16 *)(pb + CSCODE);
    U32 status;
    if (code == 1) return finish(-1); /* KillIO: nothing is ever in progress */
    if (code == 9) return finish(0);  /* track cache */
    if (code == 65) {                 /* accRun: look at every drive */
        for (drive = 1; drive <= DRIVES; ++drive) {
            s = record(dce, drive);
            port = PORT(drive);
            status = port[STATUS];
            if (!(status & PRESENT) && s[DISKINPLACE]) { /* taken out from the host side */
                s[DISKINPLACE] = 0;
                port[COMMAND] = RELEASE;
                status = port[STATUS];
            }
            if ((status & ARRIVED) && !s[DISKINPLACE]) accept(s, port, status);
            if (s[MOUNT]) {
                s[MOUNT] = 0;
                postEvent(7, drive); /* disk-inserted event */
            }
        }
        return 0;
    }
    s = record(dce, drive);
    port = PORT(drive);
    if (!s) return finish(-56);
    switch (code) {
    case 5: /* verify */
        return finish(s[DISKINPLACE] ? 0 : -65);
    case 6: /* format: an image needs none */
        return finish(!s[DISKINPLACE] ? -65 : s[WRITEPROT] ? -44 : 0);
    case 7: /* eject */
        if (s[DISKINPLACE]) {
            port[COMMAND] = EJECT;
            s[DISKINPLACE] = 0;
        }
        return finish(0);
    case 8: /* set tag buffer */
        return finish(0);
    case 23: /* drive info: a SuperDrive, internal for drive 1 and external (bit 8) for drive 2 */
        *(U32 *)(pb + CSPARAM) = drive == 1 ? 0x0004 : 0x0104;
        return finish(0);
    }
    return finish(-17);
}

int driverStatus(U8 *pb, U8 *dce) {
    int drive = *(short *)(pb + IOVREFNUM);
    U8 *s = record(dce, drive);
    U32 *list, blocks;
    int index;
    if (!s) return finish(-56);
    switch (*(U16 *)(pb + CSCODE)) {
    case 6: /* formats: the size of the disk in the drive, or 1440K for an empty drive */
        if (*(short *)(pb + CSPARAM) <= 0) return finish(-50);
        list = *(U32 **)(pb + CSPARAM + 2);
        blocks = s[DISKINPLACE] ? PORT(drive)[BLOCKS] : 2880;
        *(short *)(pb + CSPARAM) = 1;
        list[0] = blocks;
        /* Tracks, sectors and heads valid; current format; density; heads, sectors, tracks. */
        list[1] = blocks == 2880 ? 0xD2120050 : blocks == 1440 ? 0xC2090050 : 0x40000000;
        return finish(0);
    case 8: /* drive status */
        for (index = 0; index < 22; ++index) pb[CSPARAM + index] = s[index];
        return finish(0);
    case 10: /* disk type and MFM information; $FE = SWIM2 controller */
        *(U32 *)(pb + CSPARAM) = (U32)s[MFMDRIVE] << 24 | (U32)s[MFMDISK] << 16 | (U32)s[TWOMEGFMT] << 8 | 0xFE;
        return finish(0);
    case 0x5343: /* address header format: 500 kbit/s MFM */
        pb[CSPARAM] = 2;
        return finish(0);
    }
    return finish(-18);
}
