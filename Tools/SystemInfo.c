/* System Info: System 7+, 68000 instruction set, no FPU/MMU instructions.
 * Toolbox signatures: autc04/multiversal defs; selectors: Apple's Gestalt.h.
 * All writable state lives on the stack; the CODE segment is PC-relative.
 */
typedef unsigned char U8;
typedef unsigned short U16;
typedef unsigned long U32;
typedef short S16;

extern void *openDialog(void);
extern void closeDialog(void *);
extern void dialogItem(void *, int, void *, void *, void *);
extern void itemText(void *, const U8 *);
extern int modal(void);
extern void loop4096(void);

#define SAVE " movem.l %d2-%d7/%a2-%a6,-(%sp)\n"
#define RESTORE " movem.l (%sp)+,%d2-%d7/%a2-%a6\n rts\n"
__asm__(
".section .text.start,\"ax\"\n.global _start\n_start:\n"
" lea -256(%sp),%sp\n pea 252(%sp)\n .word 0xA86E\n"
" .word 0xA8FE,0xA912,0xA930,0xA9CC\n clr.l -(%sp)\n .word 0xA97B,0xA850\n"
" bsr.w systemInfo\n .word 0xA9F4\n"
".text\n.global openDialog\nopenDialog:\n" SAVE
" subq.l #4,%sp\n move.w #128,-(%sp)\n clr.l -(%sp)\n move.l #-1,-(%sp)\n .word 0xA97C\n move.l (%sp)+,%d0\n" RESTORE
".global closeDialog\ncloseDialog:\n move.l 4(%sp),%a0\n" SAVE
" move.l %a0,-(%sp)\n .word 0xA983\n" RESTORE
".global dialogItem\ndialogItem:\n move.l %sp,%a0\n" SAVE
" move.l 4(%a0),-(%sp)\n move.w 10(%a0),-(%sp)\n move.l 12(%a0),-(%sp)\n"
" move.l 16(%a0),-(%sp)\n move.l 20(%a0),-(%sp)\n .word 0xA98D\n" RESTORE
".global itemText\nitemText:\n move.l 4(%sp),%a0\n move.l 8(%sp),%a1\n" SAVE
" move.l %a0,-(%sp)\n move.l %a1,-(%sp)\n .word 0xA98F\n" RESTORE
".global modal\nmodal:\n" SAVE
" subq.l #2,%sp\n move.l %sp,%a0\n clr.l -(%sp)\n move.l %a0,-(%sp)\n .word 0xA991\n moveq #0,%d0\n move.w (%sp)+,%d0\n" RESTORE
".global memset\nmemset:\n move.l 4(%sp),%a0\n move.l 8(%sp),%d0\n move.l 12(%sp),%d1\n beq.s 2f\n1:\n move.b %d0,(%a0)+\n subq.l #1,%d1\n bne.s 1b\n2:\n move.l 4(%sp),%d0\n rts\n"
".global loop4096\nloop4096:\n move.w #4095,%d1\n moveq #0,%d0\n1:\n addq.l #1,%d0\n dbra %d1,1b\n rts\n"
);

static int gestalt(U32 selector, U32 *value) {
    register U32 d0 __asm__("d0") = selector;
    register U32 a0 __asm__("a0");
    __asm__ volatile(".word 0xA1AD" : "+d"(d0), "=a"(a0) : : "d1", "a1", "cc", "memory");
    *value = a0;
    return (S16)d0;
}

/* Software division avoids both 68020 long division and runtime-library globals. */
static U32 quotient(U32 n, U32 d) {
    U32 q=0, r=0;
    for (int bit=31; bit>=0; --bit) {
        r=(r<<1)|((n>>bit)&1);
        if (r>=d) { r-=d; q|=1UL<<bit; }
    }
    return q;
}
static void append(U8 *s, const char *text) {
    while (*text && s[0]<254) { ++s[0]; s[s[0]]=(U8)*text++; }
}
static void number(U8 *s, U32 n) {
    char digits[11]; int used=0;
    do { U32 q=quotient(n,10); digits[used++]=(char)('0'+n-q*10); n=q; } while (n);
    while (used && s[0]<254) { ++s[0]; s[s[0]]=digits[--used]; }
}
static void put(void *dialog, int item, U8 *s) {
    S16 type, rect[4]; void *handle;
    dialogItem(dialog,item,&type,&handle,rect);
    itemText(handle,s);
}
static void named(void *dialog, int item, const char *label, U32 selector, int kind) {
    U8 s[256]={0}; U32 v;
    append(s,label);
    if (gestalt(selector,&v)) append(s,"Not reported");
    else {
        const char *name=0;
        if (kind==0) {
            switch(v) {
            case 1:name="Motorola 68000";break;
            case 2:name="Motorola 68010";break;
            case 3:name="Motorola 68020";break;
            case 4:name="Motorola 68030";break;
            case 5:name="Motorola 68040 family";break;
            }
        } else if (kind==1) {
            switch(v) {
            case 0:name="None reported";break;
            case 1:name="Motorola 68881";break;
            case 2:name="Motorola 68882";break;
            case 3:name="68040 built-in FPU";break;
            }
        } else {
            switch(v) {
            case 0:name="None reported";break;
            case 1:name="Address Management Unit";break;
            case 2:name="Motorola 68851 PMMU";break;
            case 3:name="68030 built-in MMU";break;
            case 4:name="68040 built-in MMU";break;
            case 5:name="Emulated MMU";break;
            }
        }
        if (name) append(s,name); else { append(s,"Unknown ID "); number(s,v); }
    }
    put(dialog,item,s);
}
static void report(void *dialog) {
    U8 s[256]={0}; U32 v;
    named(dialog,4,"CPU:  ",0x70726F63,0);
    named(dialog,5,"FPU:  ",0x66707520,1);
    named(dialog,6,"MMU:  ",0x6D6D7520,2);
    append(s,"Clock:  ");
    if (!gestalt(0x70636C6B,&v) && v) {
        number(s,quotient(v,1000000)); append(s,".");
        U32 fraction=quotient(v,1000)-quotient(v,1000000)*1000;
        if (fraction<100) append(s,"0");
        if (fraction<10) append(s,"0");
        number(s,fraction); append(s," MHz (OS-reported)");
    } else if (!gestalt(0x6D636C6B,&v) && v) {
        number(s,v); append(s," MHz (OS-reported)");
    } else append(s,"Not reported by this system");
    put(dialog,7,s);
    s[0]=0; append(s,"Physical RAM:  ");
    if (!gestalt(0x72616D20,&v)) { number(s,v>>10); append(s," KB"); }
    else append(s,"Not reported");
    put(dialog,8,s);
    s[0]=0; append(s,"System:  ");
    if (!gestalt(0x73797376,&v)) {
        number(s,((v>>12)&15)*10+((v>>8)&15)); append(s,".");
        number(s,(v>>4)&15); append(s,"."); number(s,v&15);
    } else append(s,"Not reported");
    put(dialog,9,s);
    s[0]=0; append(s,"Machine ID:  ");
    if (!gestalt(0x6D616368,&v)) number(s,v); else append(s,"Not reported");
    put(dialog,10,s);
    s[0]=0; append(s,"Addressing:  ");
    if (!gestalt(0x61646472,&v)) append(s,(v&1)?"32-bit":"24-bit");
    else append(s,"Not reported");
    put(dialog,11,s);
}
static U32 tickCount(void) {
    U32 value;
    __asm__ volatile("move.l 0x016A,%0" : "=d"(value) : : "memory");
    return value;
}
static void benchmark(void *dialog) {
    U8 s[256]={0};
    U32 start=tickCount(), elapsed=0, loops=0;
    /* Interrupts remain enabled. Bound the work even if the guest tick clock stalls. */
    do { loop4096(); ++loops; elapsed=tickCount()-start; } while (elapsed<60 && loops<65535);
    append(s,"Speed:  ");
    if (elapsed<60) append(s,"Guest tick clock did not advance normally");
    else {
        U32 rate=quotient(loops<<12,elapsed)*60;
        number(s,rate); append(s," loop iterations/sec (not MHz)");
    }
    put(dialog,12,s);
}
void systemInfo(void) {
    void *dialog=openDialog();
    if (!dialog) return;
    report(dialog);
    for (;;) {
        int item=modal();
        if (item==1) break;
        if (item==2) benchmark(dialog);
        if (item==3) report(dialog);
    }
    closeDialog(dialog);
}
