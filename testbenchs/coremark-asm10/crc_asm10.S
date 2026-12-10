/* asm10: CRC kernels.
 *
 * Same table-driven byte CRC as asm9 (crc_asm3.S); the table is the byte form
 * of the bit-serial crcu8() in coremark/core_util.c and was validated
 * end-to-end by CoreMark's crcfinal (0xfcaf at 10 iterations).
 *
 * Changes vs asm9:
 *   - crcu32() is four straight-line table steps (asm9 called crcu16() twice,
 *     paying two call/ret pairs, two stack frames and two `la` per call);
 *   - crc16() no longer sign-extends its argument: crcu16 only reads bits
 *     0..15 of the value, so the slli/srli pair was dead.
 */
    .macro PUSH_S
    addi    sp, sp, -48
    sd      s0, 0(sp)
    sd      s1, 8(sp)
    sd      s2, 16(sp)
    sd      s3, 24(sp)
    sd      s4, 32(sp)
    sd      s5, 40(sp)
    .endm
    .macro POP_S
    ld      s0, 0(sp)
    ld      s1, 8(sp)
    ld      s2, 16(sp)
    ld      s3, 24(sp)
    ld      s4, 32(sp)
    ld      s5, 40(sp)
    addi    sp, sp, 48
    .endm

/* one 16-bit CRC step: cv = crcu16(av, cv); av is clobbered, tb = crc_tab */
    .macro CRCU16_STEP av, cv, tb, t2
    xor     \t2, \av, \cv
    andi    \t2, \t2, 0xff
    srli    \cv, \cv, 8
    slli    \t2, \t2, 1
    add     \t2, \t2, \tb
    lhu     \t2, 0(\t2)
    xor     \cv, \cv, \t2
    srli    \av, \av, 8
    andi    \av, \av, 0xff
    xor     \av, \av, \cv
    andi    \av, \av, 0xff
    srli    \cv, \cv, 8
    slli    \av, \av, 1
    add     \av, \av, \tb
    lhu     \av, 0(\av)
    xor     \cv, \cv, \av
    .endm

    .section .text.crc_asm, "ax", @progbits

    .globl  crcu8
    .type   crcu8, @function
crcu8:
    xor     t0, a0, a1
    andi    t0, t0, 0xff
    srli    a0, a1, 8
    la      t1, crc_tab
    slli    t0, t0, 1
    add     t1, t1, t0
    lhu     t2, 0(t1)
    xor     a0, a0, t2
    ret
    .size   crcu8, . - crcu8

    .globl  crcu16
    .type   crcu16, @function
crcu16:
    la      t1, crc_tab
    CRCU16_STEP a0, a1, t1, t2
    mv      a0, a1
    ret
    .size   crcu16, . - crcu16

    .globl  crc16
    .type   crc16, @function
crc16:
    j       crcu16
    .size   crc16, . - crc16

    .globl  crcu32
    .type   crcu32, @function
crcu32:
    la      t1, crc_tab
    srli    t3, a0, 16
    CRCU16_STEP a0, a1, t1, t2
    CRCU16_STEP t3, a1, t1, t2
    mv      a0, a1
    ret
    .size   crcu32, . - crcu32

    .section .rodata, "a", @progbits
    .align  2
crc_tab:
    .short 0x0000, 0xc0c1, 0xc181, 0x0140, 0xc301, 0x03c0, 0x0280, 0xc241
    .short 0xc601, 0x06c0, 0x0780, 0xc741, 0x0500, 0xc5c1, 0xc481, 0x0440
    .short 0xcc01, 0x0cc0, 0x0d80, 0xcd41, 0x0f00, 0xcfc1, 0xce81, 0x0e40
    .short 0x0a00, 0xcac1, 0xcb81, 0x0b40, 0xc901, 0x09c0, 0x0880, 0xc841
    .short 0xd801, 0x18c0, 0x1980, 0xd941, 0x1b00, 0xdbc1, 0xda81, 0x1a40
    .short 0x1e00, 0xdec1, 0xdf81, 0x1f40, 0xdd01, 0x1dc0, 0x1c80, 0xdc41
    .short 0x1400, 0xd4c1, 0xd581, 0x1540, 0xd701, 0x17c0, 0x1680, 0xd641
    .short 0xd201, 0x12c0, 0x1380, 0xd341, 0x1100, 0xd1c1, 0xd081, 0x1040
    .short 0xf001, 0x30c0, 0x3180, 0xf141, 0x3300, 0xf3c1, 0xf281, 0x3240
    .short 0x3600, 0xf6c1, 0xf781, 0x3740, 0xf501, 0x35c0, 0x3480, 0xf441
    .short 0x3c00, 0xfcc1, 0xfd81, 0x3d40, 0xff01, 0x3fc0, 0x3e80, 0xfe41
    .short 0xfa01, 0x3ac0, 0x3b80, 0xfb41, 0x3900, 0xf9c1, 0xf881, 0x3840
    .short 0x2800, 0xe8c1, 0xe981, 0x2940, 0xeb01, 0x2bc0, 0x2a80, 0xea41
    .short 0xee01, 0x2ec0, 0x2f80, 0xef41, 0x2d00, 0xedc1, 0xec81, 0x2c40
    .short 0xe401, 0x24c0, 0x2580, 0xe541, 0x2700, 0xe7c1, 0xe681, 0x2640
    .short 0x2200, 0xe2c1, 0xe381, 0x2340, 0xe101, 0x21c0, 0x2080, 0xe041
    .short 0xa001, 0x60c0, 0x6180, 0xa141, 0x6300, 0xa3c1, 0xa281, 0x6240
    .short 0x6600, 0xa6c1, 0xa781, 0x6740, 0xa501, 0x65c0, 0x6480, 0xa441
    .short 0x6c00, 0xacc1, 0xad81, 0x6d40, 0xaf01, 0x6fc0, 0x6e80, 0xae41
    .short 0xaa01, 0x6ac0, 0x6b80, 0xab41, 0x6900, 0xa9c1, 0xa881, 0x6840
    .short 0x7800, 0xb8c1, 0xb981, 0x7940, 0xbb01, 0x7bc0, 0x7a80, 0xba41
    .short 0xbe01, 0x7ec0, 0x7f80, 0xbf41, 0x7d00, 0xbdc1, 0xbc81, 0x7c40
    .short 0xb401, 0x74c0, 0x7580, 0xb541, 0x7700, 0xb7c1, 0xb681, 0x7640
    .short 0x7200, 0xb2c1, 0xb381, 0x7340, 0xb101, 0x71c0, 0x7080, 0xb041
    .short 0x5000, 0x90c1, 0x9181, 0x5140, 0x9301, 0x53c0, 0x5280, 0x9241
    .short 0x9601, 0x56c0, 0x5780, 0x9741, 0x5500, 0x95c1, 0x9481, 0x5440
    .short 0x9c01, 0x5cc0, 0x5d80, 0x9d41, 0x5f00, 0x9fc1, 0x9e81, 0x5e40
    .short 0x5a00, 0x9ac1, 0x9b81, 0x5b40, 0x9901, 0x59c0, 0x5880, 0x9841
    .short 0x8801, 0x48c0, 0x4980, 0x8941, 0x4b00, 0x8bc1, 0x8a81, 0x4a40
    .short 0x4e00, 0x8ec1, 0x8f81, 0x4f40, 0x8d01, 0x4dc0, 0x4c80, 0x8c41
    .short 0x4400, 0x84c1, 0x8581, 0x4540, 0x8701, 0x47c0, 0x4680, 0x8641
    .short 0x8201, 0x42c0, 0x4380, 0x8341, 0x4100, 0x81c1, 0x8081, 0x4040

/* Optional end-of-.text padding (build.sh ASM10_TEXT_PAD).  It lives inside a
 * kept section on purpose: -Wl,--gc-sections drops a standalone padding
 * section, which silently made the pad a no-op.  The point is to hold
 * .data/.bss at the addresses the asm9 reference ELF uses, so an A/B cycle
 * difference isolates the kernels rather than the L1D set mapping of the
 * CoreMark data blocks. */
#ifndef ASM10_TEXT_PAD_BYTES
#define ASM10_TEXT_PAD_BYTES 0
#endif
    .section .text.crc_asm, "ax", @progbits
    .space ASM10_TEXT_PAD_BYTES
